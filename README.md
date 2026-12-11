# Backup dei PC Windows con Kopia su AWS S3

Kit di autoconfigurazione per fare il backup di un PC Windows 11 su un bucket S3 con [Kopia](https://kopia.io).
Si configura un PC alla volta, compilando un **profilo JSON** e lanciando uno script.

| File | A cosa serve |
|---|---|
| `kopia-s3-installa.ps1` | Installazione e configurazione (una volta per PC, come amministratore) |
| `kopia-s3-backup.ps1` | Motore del backup, lanciato dall'attività pianificata |
| `profilo.modello.json` | Modello del profilo: da copiare in `profilo.json` e compilare |
| `profilo.json` | Configurazione di **questo** PC (non va nella repo, vedi `.gitignore`) |

## Cosa fa

- Crea il repository Kopia su S3 (`s3://BUCKET/PREFISSO/`), un repository per PC.
- Imposta retention, compressione, esclusioni e shadow copy VSS (si leggono anche i file aperti, per esempio i PST con Outlook aperto).
- Crea l'attività pianificata **Kopia backup S3**: agli orari indicati, al blocco dello schermo e alla disconnessione RDP.
- Se vuoi, configura gli avvisi email di Kopia con un qualsiasi server SMTP.
- Salta un giro se l'ultimo backup riuscito è più recente di `minutiMinimi` minuti.

## Prerequisiti (per ogni PC)

1. **KopiaUI installato** ([kopia.io/docs/installation](https://kopia.io/docs/installation/)).
2. **Bucket S3 e utente IAM** dedicati al PC, con permessi minimi sul solo bucket (esempio in [`docs/iam-policy.esempio.json`](docs/iam-policy.esempio.json), vedi *Sicurezza*). Le chiavi (`AKIA...`) e la password del repository vanno salvate nel password manager **prima** di iniziare: senza la password del repository non si ripristina nulla.
3. L'utente che usa il PC deve essere **amministratore** del PC: l'attività gira con il suo account e con privilegi elevati.
4. I file del kit in una cartella fissa, per esempio `C:\Scripts` (conviene tenerla nell'elenco `sorgenti`, così anche gli script finiscono nel backup).

## Configurare un nuovo PC

1. Copia la cartella del kit in `C:\Scripts` sul PC.
2. Copia `profilo.modello.json` in `profilo.json` e compilalo (vedi sotto).
3. Verifica senza modificare nulla:
   ```powershell
   powershell -ExecutionPolicy Bypass -File C:\Scripts\kopia-s3-installa.ps1 -VerificaSolo
   ```
   Controlla il profilo, mostra quali cartelle esistono e lo stato di repository e attività.
4. Apri PowerShell **come amministratore**, con l'utente che usa il PC, e lancia:
   ```powershell
   powershell -ExecutionPolicy Bypass -File C:\Scripts\kopia-s3-installa.ps1
   ```
   Lo script chiede le chiavi AWS, la password del repository (due volte) e, se le email sono abilitate, la password SMTP.
5. Controlla che arrivi la mail di prova (anche nello spam), poi chiudi e riapri KopiaUI per vedere il nuovo repository.

Lo script si può rilanciare senza danni: se il repository esiste lo salta, mentre policy, attività e avvisi vengono sovrascritti con i valori del profilo. Per cambiare cartelle, orari, esclusioni o email basta modificare `profilo.json` e rilanciare.

## Il profilo (`profilo.json`)

| Campo | Significato | Predefinito |
|---|---|---|
| `bucket` | Nome del bucket S3 | obbligatorio |
| `prefisso` | Prefisso nel bucket (minuscolo, senza `/` iniziali o finali) | obbligatorio |
| `regione` | Regione AWS | `eu-south-1` |
| `orari` | Orari dei backup giornalieri, formato `HH:mm` | `["13:00", "16:45"]` |
| `avviaSuBloccoSchermo` | Avvia un backup al blocco dello schermo | `true` |
| `avviaSuDisconnessioneRdp` | Avvia un backup alla disconnessione RDP | `true` |
| `minutiMinimi` | Salta il giro se l'ultimo riuscito è più recente di questi minuti | `45` |
| `retention` | Quante copie tenere: `latest`, `hourly`, `daily`, `weekly`, `monthly`, `annual` | 3 / 0 / 7 / 4 / 6 / 0 |
| `compressione` | Algoritmo di compressione di Kopia | `zstd-fastest` |
| `sorgenti` | Cartelle o file da salvare. Si possono usare `%USERPROFILE%`, `%APPDATA%`, `%LOCALAPPDATA%` | obbligatorio |
| `esclusioni` | Pattern da non salvare (sintassi `.gitignore`). Se il campo manca si esclude `.git/`; `[]` non esclude nulla | `[".git/"]` |
| `email` | Avvisi email, vedi sotto | disattivati |

Nel JSON i backslash vanno raddoppiati: `"%USERPROFILE%\\Documents"`.
Le cartelle non trovate vengono saltate e il giro termina con codice 2 (vedi *Log e diagnosi*).

`-Bucket` e `-Prefisso` da riga di comando sostituiscono i valori del profilo, utile per un modello comune a più PC.

## Avvisi email

Gli avvisi li invia Kopia stesso, con il profilo di notifica `email`, quando un backup finisce con un avviso o un errore (`gravitaMinima`, predefinita `warning`). Non arriva nulla se va tutto bene.

```json
"email": {
  "abilitata": true,
  "server": "smtp.azienda.it",
  "porta": 587,
  "utente": "backup@azienda.it",
  "identity": "",
  "da": "backup@azienda.it",
  "a": "amministratore@azienda.it",
  "cc": "",
  "gravitaMinima": "warning"
}
```

| Campo | Note |
|---|---|
| `server`, `porta` | Host e porta SMTP del provider |
| `utente` | Username di login SMTP (spesso coincide con l'indirizzo email) |
| `identity` | Identity SMTP, quasi sempre vuota |
| `da`, `a`, `cc` | Mittente, destinatario, copia conoscenza opzionale |
| `gravitaMinima` | `warning` o `error` |

La **password SMTP non sta nel profilo**: viene chiesta durante l'installazione o letta dalla variabile `KOPIA_SMTP_PASSWORD`.

Esempi:

| Provider | `server` | `porta` | Password |
|---|---|---|---|
| Gmail | `smtp.gmail.com` | `587` | password per le app (verifica in due passaggi attiva) |
| Microsoft 365 | `smtp.office365.com` | `587` | password dell'account; l'SMTP autenticato va abilitato per la casella |
| Aruba (caselle di dominio) | `smtps.aruba.it` | `587` (non `465`) | quella della casella; il mittente (`da`) deve essere la casella stessa |
| Server SMTP aziendale / hosting | quello del provider | `587` (o `25`) | quella della casella |

**Sicurezza del collegamento.** Kopia non ha un'opzione per scegliere il tipo di cifratura: usa STARTTLS quando il server lo offre. Preferisci quindi la porta **587**. La porta 465 (TLS implicito) probabilmente non funziona: se la mail di prova non arriva, cambia porta.

Per Gmail gli spazi nella password per le app vengono tolti in automatico.

Se un PC era stato configurato con la versione precedente dello script (profilo di notifica `gmail`), il nuovo script lo elimina e crea il profilo `email`, così non arrivano mail doppie.

## Uso non interattivo

```powershell
$env:AWS_ACCESS_KEY_ID     = '...'
$env:AWS_SECRET_ACCESS_KEY = '...'
$env:KOPIA_PASSWORD        = '...'
$env:KOPIA_SMTP_PASSWORD   = '...'
powershell -ExecutionPolicy Bypass -File C:\Scripts\kopia-s3-installa.ps1 -Silenzioso -AvviaPrimoBackup
```

`-Silenzioso` toglie le domande di conferma e la pausa finale. Se mancano chiavi o password necessarie, lo script si ferma con un errore invece di aspettare. Le variabili valgono solo per quella sessione di PowerShell: non salvarle in script o nel profilo.

## Log e diagnosi

- Log mensili (ultimi 6 mesi): `%LOCALAPPDATA%\kopia\backup-s3\backup-AAAA-MM.log`.
- `ultimo-ok.txt` nella stessa cartella: data dell'ultimo backup riuscito.
- Stato dell'attività: `Get-ScheduledTaskInfo -TaskName 'Kopia backup S3'`.
- Controllo completo: `kopia-s3-installa.ps1 -VerificaSolo`.

Codici di uscita del backup:

| Codice | Significato |
|---|---|
| 0 | Backup riuscito |
| 2 | Backup riuscito, ma qualche cartella delle `sorgenti` non esiste |
| 3 | Configurazione: manca `kopia.exe`, il repository o il profilo, o nessuna cartella valida |
| 99 | Errore nell'avvio di Kopia |

Limite noto: se il PC è spento, nessuno è collegato o l'attività non parte, non arriva nessuna mail. Ogni tanto controlla `kopia snapshot list --all` o il file `ultimo-ok.txt`.

## Sicurezza

### Dove stanno i segreti

| Segreto | Dove | Note |
|---|---|---|
| Chiavi AWS (`AKIA...`) | Chieste durante l'installazione; Kopia le conserva nel file `%APPDATA%\kopia\repository-s3.config` del profilo utente | Protette dai permessi del profilo Windows. Usa un utente IAM per PC con permessi minimi, così una chiave rubata non apre gli altri PC |
| Password del repository | Chiesta durante l'installazione; Kopia la conserva per l'utente | I dati sono cifrati lato client da Kopia prima di arrivare su S3: senza questa password il contenuto del bucket è illeggibile, **anche per te** |
| Password SMTP | Chiesta durante l'installazione; Kopia la salva nel profilo di notifica del repository | Usa una casella dedicata agli avvisi o una password per le app, non la password personale |

Nel profilo e nella repo **non ci sono segreti**. `profilo.json` è comunque escluso dalla repo (contiene nomi di bucket e indirizzi email). Le variabili d'ambiente dell'uso non interattivo valgono solo per quella sessione: non scriverle in script o nel profilo.

Lo script passa la password SMTP a Kopia come argomento (`--smtp-password`): durante la configurazione compare quindi per qualche istante nella riga di comando del processo, visibile ad altri utenti del PC con privilegi di amministratore. Le chiavi AWS e la password del repository passano invece da variabili d'ambiente del processo. Per questo la configurazione va fatta su PC non condivisi con persone di cui non ci si fida.

### Utente IAM e bucket

Un utente IAM per ogni PC, con una policy limitata al solo prefisso del PC: vedi [`docs/iam-policy.esempio.json`](docs/iam-policy.esempio.json) (sostituisci `NOME-BUCKET` e `nome-pc`; prova con un primo backup, perché i permessi esatti dipendono dalla versione di Kopia). Sul bucket è bene attivare:

- **Block Public Access** su tutto il bucket;
- **Versioning**, per recuperare dati dopo una cancellazione accidentale o una chiave compromessa (aggiungi una regola di scadenza per le versioni non correnti, altrimenti lo spazio cresce);
- cifratura predefinita lato server (SSE-S3), in aggiunta a quella di Kopia.

### Modello di fiducia degli script

Il backup gira con **privilegi elevati** (per le shadow copy VSS). Chi riesce a modificare gli script o il profilo ottiene quindi l'esecuzione di codice come amministratore. Per questo `kopia-s3-installa.ps1`:

- rende la cartella del kit (e il suo contenuto) scrivibile **solo da amministratori e SYSTEM**; l'utente del PC la può solo leggere ed eseguire. Un programma lanciato dall'utente senza elevazione non può quindi alterare gli script per farsi eseguire elevato al backup successivo;
- controlla il profilo prima di usarlo (formato di bucket, prefisso e regione, percorsi assoluti e senza virgolette) e passa i valori a Kopia come argomenti singoli, senza costruire comandi da testo;
- avvisa se `kopia.exe` si trova in una cartella scrivibile senza privilegi (`%LOCALAPPDATA%`): installa KopiaUI per tutti gli utenti.

Conseguenza pratica: per **modificare `profilo.json`**, fare `git pull` o rilanciare lo script serve un terminale o un editor **aperto come amministratore**. Metti la cartella in un percorso che non sia condiviso con altri utenti (per esempio `C:\Scripts`).

### Lo script non è firmato

Si lancia con `-ExecutionPolicy Bypass` solo per questo comando. Prima di eseguire una copia scaricata, leggi gli script: sono pochi e commentati.

## Aggiornare un PC configurato con una versione precedente

Le versioni precedenti usavano `kopia-s3-sorgenti.txt` e i parametri `-Bucket` / `-Prefisso`.

1. Crea `profilo.json` con le stesse cartelle (ex `kopia-s3-sorgenti.txt`), lo stesso bucket e lo stesso prefisso.
2. Sostituisci i due script in `C:\Scripts` con quelli nuovi.
3. Rilancia `kopia-s3-installa.ps1` come amministratore: il repository esistente viene riutilizzato.
4. Cancella `kopia-s3-sorgenti.txt`: non viene più letto.

Se il PC è stato installato con una versione di `kopia-s3-installa.ps1` precedente alla correzione di esclusioni e permessi, rilancia lo script aggiornato come amministratore. Quelle versioni avevano due difetti:

- **esclusioni non applicate**: la policy globale restava senza esclusioni (nemmeno `.git/`). Si verifica con `kopia policy show --global`;
- **permessi della cartella del kit**: i file che ereditavano i permessi restavano senza alcun permesso, compreso `profilo.json`. Il backup finiva con codice 3 e altri script nella cartella non partivano. I file con permessi propri restavano invece modificabili dall'utente del PC.


## Sviluppo

Gli script usano solo caratteri ASCII (Windows PowerShell 5.1 legge male l'UTF-8 senza BOM): niente lettere accentate nel codice, usare `e'`. Prima di ogni commit controlla che non ci siano segreti o file `profilo.json`.

## Licenza

[MIT](LICENSE). Kopia è un progetto separato, con la sua licenza. Il kit è fornito senza garanzie: **prova sempre un ripristino** prima di fidarti di un backup.
