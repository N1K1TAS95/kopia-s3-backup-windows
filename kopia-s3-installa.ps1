# Installazione del backup Kopia su AWS S3 per un PC Windows (una volta per PC).
# Istruzioni complete: README.md
#
# Tutta la configurazione sta in profilo.json (copia di profilo.modello.json) nella stessa cartella.
# I segreti NON stanno nel profilo: chiavi AWS, password del repository e password SMTP vengono chiesti
# durante l'esecuzione, oppure letti da queste variabili d'ambiente (per l'uso non interattivo):
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, KOPIA_PASSWORD, KOPIA_SMTP_PASSWORD
#
# Da PowerShell aperto come amministratore, con l'utente che usa il PC (deve essere amministratore del PC):
#   powershell -ExecutionPolicy Bypass -File C:\Scripts\kopia-s3-installa.ps1
#
# Opzioni:
#   -Profilo <file>      profilo da usare (predefinito: profilo.json accanto allo script)
#   -Bucket / -Prefisso  sostituiscono i valori del profilo
#   -Silenzioso          nessuna domanda di conferma e nessuna pausa finale
#   -AvviaPrimoBackup    avvia il primo backup alla fine (in modo interattivo viene chiesto)
#   -VerificaSolo        controlla profilo, repository e attivita' senza modificare nulla
#
# Si puo' rilanciare: salta il repository se esiste gia' e sovrascrive attivita' e impostazioni.

param(
    [string]$Profilo = (Join-Path $PSScriptRoot 'profilo.json'),
    [string]$Bucket,
    [string]$Prefisso,
    [switch]$Silenzioso,
    [switch]$AvviaPrimoBackup,
    [switch]$VerificaSolo
)
$ErrorActionPreference = 'Stop'
$script   = Join-Path $PSScriptRoot 'kopia-s3-backup.ps1'
$cfg      = Join-Path $env:APPDATA 'kopia\repository-s3.config'
$nomeTask = 'Kopia backup S3'
$nomeProfiloMail = 'email'

function Stop-Installa([string]$msg) {
    Write-Host $msg -ForegroundColor Red
    if (-not $Silenzioso) { Read-Host 'Invio per chiudere' }
    exit 1
}
function Write-Passo([string]$msg) { Write-Host ''; Write-Host "=== $msg ===" -ForegroundColor Cyan }
function ConvertTo-PlainText([Security.SecureString]$s) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }   # azzera la copia in memoria
}
function Get-Valore($oggetto, [string]$nome, $predefinito) {
    if ($oggetto -and $oggetto.PSObject.Properties[$nome] -and $null -ne $oggetto.$nome -and "$($oggetto.$nome)" -ne '') { return $oggetto.$nome }
    return $predefinito
}

# --- Lettura e controllo del profilo ---
Write-Passo 'Profilo'
if (-not (Test-Path -LiteralPath $Profilo)) {
    Stop-Installa "Profilo non trovato: $Profilo`nCopiare profilo.modello.json in profilo.json e compilarlo (vedi README.md)."
}
try { $p = Get-Content -Raw -Encoding UTF8 -LiteralPath $Profilo | ConvertFrom-Json }
catch { Stop-Installa "Il profilo non e' un JSON valido: $_" }

if ($Bucket)   { $p | Add-Member -NotePropertyName bucket   -NotePropertyValue $Bucket   -Force }
if ($Prefisso) { $p | Add-Member -NotePropertyName prefisso -NotePropertyValue $Prefisso -Force }

$regione   = [string](Get-Valore $p 'regione' 'eu-south-1')
$orari     = @(Get-Valore $p 'orari' @('13:00', '16:45')) | ForEach-Object { "$_" }
$bloccoSch = [bool](Get-Valore $p 'avviaSuBloccoSchermo' $true)
$rdp       = [bool](Get-Valore $p 'avviaSuDisconnessioneRdp' $true)
$ret       = Get-Valore $p 'retention' $null
$compress  = [string](Get-Valore $p 'compressione' 'zstd-fastest')
$sorgenti  = @(Get-Valore $p 'sorgenti' @()) | Where-Object { $_ } | ForEach-Object { "$_".Trim() }
# Se "esclusioni" non c'e' nel profilo si esclude solo .git/; un elenco vuoto ([]) non esclude nulla.
if ($p.PSObject.Properties['esclusioni']) { $esclusioni = @($p.esclusioni) } else { $esclusioni = @('.git/') }
$esclusioni = @($esclusioni | Where-Object { $_ } | ForEach-Object { "$_" })
$mail      = Get-Valore $p 'email' $null
$mailOn    = [bool](Get-Valore $mail 'abilitata' $false)

$errori = @()
if (-not (Get-Valore $p 'bucket' $null))   { $errori += '"bucket" mancante' }
if (-not (Get-Valore $p 'prefisso' $null)) { $errori += '"prefisso" mancante' }
if ($sorgenti.Count -eq 0)                 { $errori += '"sorgenti" vuoto: nessuna cartella da salvare' }
# Valori che finiscono nella riga di comando di Kopia o in un percorso S3: solo caratteri attesi.
if ($p.bucket -and ([string]$p.bucket).Trim() -notmatch '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$') { $errori += '"bucket" non valido (3-63 caratteri: minuscole, cifre, punti, trattini)' }
if ($p.prefisso -and ([string]$p.prefisso).Trim().Trim('/') -notmatch '^[A-Za-z0-9._/-]+$') { $errori += '"prefisso" non valido (solo lettere, cifre, . _ - /)' }
if ($regione -notmatch '^[a-z]{2}(-[a-z]+)+-\d$') { $errori += "regione non valida: '$regione'" }
foreach ($s in $sorgenti) {
    $x = [Environment]::ExpandEnvironmentVariables($s)
    if ($x.Contains('"') -or -not [IO.Path]::IsPathRooted($x)) { $errori += "sorgente non valida (serve un percorso assoluto, senza virgolette): $s" }
}
if ($orari.Count -eq 0 -and -not $bloccoSch -and -not $rdp) { $errori += 'nessun avvio previsto: "orari" vuoto e blocco schermo / RDP disattivati' }
foreach ($o in $orari) { if ($o -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { $errori += "orario non valido: '$o' (usare HH:mm)" } }
if ($mailOn) {
    foreach ($c in 'server', 'porta', 'utente', 'da', 'a') {
        if (-not (Get-Valore $mail $c $null)) { $errori += "email.$c mancante (email abilitata)" }
    }
    $porta = Get-Valore $mail 'porta' 0
    if ($porta -notmatch '^\d+$' -or [int]$porta -lt 1 -or [int]$porta -gt 65535) { $errori += "email.porta non valida: '$porta'" }
}
if ($errori.Count -gt 0) {
    $errori | ForEach-Object { Write-Host "  ERRORE: $_" -ForegroundColor Red }
    Stop-Installa "Profilo non valido: $Profilo"
}
$bucketV   = ([string]$p.bucket).Trim()
$prefissoV = ([string]$p.prefisso).Trim().Trim('/').ToLower() + '/'
Write-Host "Profilo letto: $Profilo" -ForegroundColor Green

# --- 0. Controlli ---
Write-Passo '0. Controlli'
$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$io = [Security.Principal.WindowsIdentity]::GetCurrent().Name
if (-not $elevated) {
    if ($VerificaSolo) { Write-Host 'Nota: non sei amministratore (per la sola verifica va bene).' -ForegroundColor Yellow }
    else { Stop-Installa 'Lanciare da PowerShell aperto come amministratore.' }
}
$console = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $VerificaSolo -and $console -and ($console -ne $io)) {
    Stop-Installa "Lo script gira come $io ma sul PC e' collegato $console. Va lanciato come amministratore con l'utente che usa il PC (che deve essere amministratore del PC)."
}

$kopia = @(
    "$env:ProgramFiles\KopiaUI\resources\server\kopia.exe"
    "$env:LOCALAPPDATA\Programs\KopiaUI\resources\server\kopia.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $kopia)              { Stop-Installa 'kopia.exe non trovato: installare KopiaUI.' }
if (-not (Test-Path $script)) { Stop-Installa "Manca $script" }

Write-Host "Utente:     $io"
Write-Host "Kopia:      $kopia"
if ($kopia -like "$env:LOCALAPPDATA*") {
    Write-Host "ATTENZIONE: kopia.exe e' in una cartella scrivibile senza privilegi ($env:LOCALAPPDATA): l'attivita' lo eseguirebbe elevato. Meglio KopiaUI installato per tutti gli utenti (Program Files)." -ForegroundColor Yellow
}
Write-Host "Repository: s3://$bucketV/$prefissoV ($regione)"
Write-Host "Orari:      $($orari -join ', ')$(if ($bloccoSch) { ' + blocco schermo' })$(if ($rdp) { ' + disconnessione RDP' })"
if ($mailOn) { Write-Host "Email:      $($mail.server):$($mail.porta) utente $($mail.utente) -> $($mail.a)" } else { Write-Host 'Email:      non configurate' }
Write-Host 'Cartelle da salvare:'
foreach ($riga in $sorgenti) {
    $pp = [Environment]::ExpandEnvironmentVariables($riga)
    if (Test-Path -LiteralPath $pp) { Write-Host "  OK      $pp" } else { Write-Host "  MANCA   $pp" -ForegroundColor Yellow }
}

# --- Solo verifica: nessuna modifica ---
if ($VerificaSolo) {
    Write-Passo 'Verifica (nessuna modifica)'
    if (Test-Path $cfg) {
        Write-Host "Repository: configurazione presente ($cfg)" -ForegroundColor Green
        & $kopia --config-file=$cfg repository status 2>&1 | Select-Object -First 12 | ForEach-Object { Write-Host "  $_" }
    } else { Write-Host "Repository: non ancora creato ($cfg)" -ForegroundColor Yellow }
    $t = Get-ScheduledTask -TaskName $nomeTask -ErrorAction SilentlyContinue
    if ($t) {
        $i = Get-ScheduledTaskInfo -TaskName $nomeTask
        Write-Host "Attivita':  '$nomeTask' stato $($t.State), ultima esecuzione $($i.LastRunTime), esito $($i.LastTaskResult)" -ForegroundColor Green
    } else { Write-Host "Attivita':  '$nomeTask' non presente" -ForegroundColor Yellow }
    exit 0
}

if (-not $Silenzioso) { if ((Read-Host 'Procedere? (s/n)') -ne 's') { exit 0 } }

# --- 1. Repository ---
Write-Passo '1. Repository su S3'
if (Test-Path $cfg) {
    Write-Host "Esiste gia' $cfg : salto la creazione." -ForegroundColor Yellow
} else {
    $impostateDaQui = $false
    if (-not ($env:AWS_ACCESS_KEY_ID -and $env:AWS_SECRET_ACCESS_KEY)) {
        if ($Silenzioso) { Stop-Installa 'Repository da creare: in modalita'' silenziosa servono AWS_ACCESS_KEY_ID e AWS_SECRET_ACCESS_KEY.' }
        $ak = Read-Host 'Access Key ID dell''utente IAM (AKIA...)'
        $sk = Read-Host 'Secret Access Key' -AsSecureString
        $env:AWS_ACCESS_KEY_ID     = $ak.Trim()
        $env:AWS_SECRET_ACCESS_KEY = (ConvertTo-PlainText $sk).Trim()
        $impostateDaQui = $true
    }
    if (-not $env:KOPIA_PASSWORD) {
        if ($Silenzioso) { Stop-Installa 'Repository da creare: in modalita'' silenziosa serve KOPIA_PASSWORD.' }
        Write-Host ''
        Write-Host 'Ora Kopia chiede la PASSWORD DEL REPOSITORY (due volte): salvarla prima nel password manager.' -ForegroundColor Yellow
    }
    & $kopia --config-file=$cfg repository create s3 --bucket=$bucketV --region=$regione --prefix=$prefissoV `
        --description="$env:COMPUTERNAME su S3"
    $rc = $LASTEXITCODE
    if ($impostateDaQui) { Remove-Item Env:AWS_ACCESS_KEY_ID, Env:AWS_SECRET_ACCESS_KEY -ErrorAction SilentlyContinue }
    if ($rc -ne 0) { Stop-Installa "Creazione del repository fallita (codice $rc). Se il prefisso ha gia' un repository, usare 'repository connect' (vedi README.md)." }
}

# --- 2. Conservazione, compressione, esclusioni ---
Write-Passo '2. Conservazione ed esclusioni'
$polArgs = @("--config-file=$cfg", 'policy', 'set', '--global',
    "--keep-latest=$(Get-Valore $ret 'latest' 3)",
    "--keep-hourly=$(Get-Valore $ret 'hourly' 0)",
    "--keep-daily=$(Get-Valore $ret 'daily' 7)",
    "--keep-weekly=$(Get-Valore $ret 'weekly' 4)",
    "--keep-monthly=$(Get-Valore $ret 'monthly' 6)",
    "--keep-annual=$(Get-Valore $ret 'annual' 0)",
    "--compression=$compress", '--enable-volume-shadow-copy=when-available', '--clear-ignore')
& $kopia @polArgs
if ($LASTEXITCODE -ne 0) { Stop-Installa 'Errore nelle policy.' }
# Le esclusioni vanno aggiunte con un secondo comando: se --clear-ignore e --add-ignore sono nello stesso
# comando, Kopia applica solo la cancellazione e la policy resta senza esclusioni.
if ($esclusioni.Count -gt 0) {
    $ignArgs = @("--config-file=$cfg", 'policy', 'set', '--global')
    foreach ($e in $esclusioni) { $ignArgs += "--add-ignore=$e" }
    & $kopia @ignArgs
    if ($LASTEXITCODE -ne 0) { Stop-Installa 'Errore nelle esclusioni.' }
}
# Controllo: le esclusioni devono risultare nella policy globale.
$polJson = (& $kopia --config-file=$cfg policy show --global --json 2>$null) -join "`n"
$ignorate = @()
try { $ignorate = @(($polJson | ConvertFrom-Json).files.ignore) } catch { }
$assenti = @($esclusioni | Where-Object { $ignorate -notcontains $_ })
if ($assenti.Count -gt 0) { Stop-Installa "Esclusioni non applicate alla policy globale: $($assenti -join ', ')" }
Write-Host "Policy globale aggiornata ($($esclusioni.Count) esclusioni)." -ForegroundColor Green

# --- 3. Attivita' pianificata ---
Write-Passo "3. Attivita' pianificata"
# Il backup legge sempre profilo.json dalla cartella del kit: se si e' usato un altro file, lo si copia li'.
$profiloKit = Join-Path $PSScriptRoot 'profilo.json'
if ((Resolve-Path -LiteralPath $Profilo).Path -ne $profiloKit) {
    Copy-Item -LiteralPath $Profilo -Destination $profiloKit -Force
    Write-Host "Profilo copiato in $profiloKit (e' quello che usa il backup)."
}
# Il backup gira con privilegi elevati: chi puo' modificare questi file (o sostituirli, avendo accesso alla cartella)
# otterrebbe l'esecuzione di codice come amministratore. La cartella del kit e il suo contenuto sono quindi
# scrivibili solo da amministratori e SYSTEM; l'utente del PC li puo' solo leggere ed eseguire.
# Per modificare il profilo o aggiornare il kit serve un editor o un terminale aperto come amministratore.
# 1) La cartella riceve in un solo passo un elenco completo e protetto (niente ereditarieta' dal disco, niente
#    altre voci): non si usa icacls /T con (OI)(CI), che sui file che ereditavano lascia un elenco vuoto
#    (file illeggibili anche per il backup) e non tocca i file con permessi propri.
# 2) Tutto il contenuto torna a ereditare dalla cartella (icacls /reset), anche i file con permessi propri.
$ereditaTutto = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
foreach ($r in @(
        @((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'), 'FullControl'),
        @((New-Object Security.Principal.SecurityIdentifier 'S-1-5-18'), 'FullControl'),
        @([Security.Principal.WindowsIdentity]::GetCurrent().User, 'ReadAndExecute'))) {
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($r[0], $r[1], $ereditaTutto, 'None', 'Allow')))
}
try { (Get-Item -LiteralPath $PSScriptRoot).SetAccessControl($acl) }
catch { Stop-Installa "Errore nei permessi di ${PSScriptRoot}: $_" }
if (Get-ChildItem -LiteralPath $PSScriptRoot -Force) {
    icacls (Join-Path $PSScriptRoot '*') /reset /T /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { Stop-Installa "Errore nei permessi dei file in $PSScriptRoot" }
}
Write-Host 'Cartella del kit: scrittura solo per amministratori e SYSTEM (l''utente del PC puo'' solo leggere ed eseguire).'
$triggers = @()
foreach ($o in $orari) { $triggers += New-ScheduledTaskTrigger -Daily -At $o }
$cls = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskSessionStateChangeTrigger'
$stati = @()
if ($bloccoSch) { $stati += 7 }   # 7 = blocco schermo
if ($rdp)       { $stati += 4 }   # 4 = disconnessione RDP
foreach ($state in $stati) {
    $t = New-CimInstance -CimClass $cls -ClientOnly
    $t.StateChange = $state; $t.UserId = $io; $t.Delay = 'PT2M'; $t.Enabled = $true
    $triggers += $t
}
$action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
$principal = New-ScheduledTaskPrincipal -UserId $io -LogonType Interactive -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Hours 12) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $nomeTask -Action $action -Trigger $triggers -Principal $principal -Settings $settings `
    -Description "Backup di $env:COMPUTERNAME con Kopia su S3 ($bucketV): ore $($orari -join ', '), blocco schermo, disconnessione RDP. Script: $script" -Force | Out-Null
Write-Host "Attivita' '$nomeTask' creata." -ForegroundColor Green

# --- 4. Avvisi email ---
Write-Passo '4. Avvisi email'
if (-not $mailOn) {
    Write-Host 'Email non abilitate nel profilo (email.abilitata = false): salto.'
} else {
    $pw = $env:KOPIA_SMTP_PASSWORD
    if (-not $pw) {
        if ($Silenzioso) { Write-Host 'Modalita'' silenziosa senza KOPIA_SMTP_PASSWORD: avvisi email NON configurati.' -ForegroundColor Yellow }
        else { $pw = ConvertTo-PlainText (Read-Host "Password SMTP di $($mail.utente) (per Gmail: password per le app)" -AsSecureString) }
    }
    if ($pw) {
        if ("$($mail.server)" -eq 'smtp.gmail.com') { $pw = $pw -replace '\s', '' }   # le password per le app di Gmail si copiano con spazi
        # Un eventuale profilo vecchio con altro nome (versioni precedenti: 'gmail') andrebbe in doppione.
        foreach ($vecchio in 'gmail') {
            if ($vecchio -ne $nomeProfiloMail) { & $kopia --config-file=$cfg notification profile delete --profile-name=$vecchio 2>&1 | Out-Null }
        }
        $mailArgs = @("--config-file=$cfg", 'notification', 'profile', 'configure', 'email', "--profile-name=$nomeProfiloMail",
            "--smtp-server=$($mail.server)", "--smtp-port=$($mail.porta)", "--smtp-username=$($mail.utente)", "--smtp-password=$pw",
            "--mail-from=$($mail.da)", "--mail-to=$($mail.a)", "--min-severity=$(Get-Valore $mail 'gravitaMinima' 'warning')",
            '--send-test-notification')
        $identity = Get-Valore $mail 'identity' ''
        if ($identity) { $mailArgs += "--smtp-identity=$identity" }
        $cc = Get-Valore $mail 'cc' ''
        if ($cc) { $mailArgs += "--mail-cc=$cc" }
        & $kopia @mailArgs
        $rc = $LASTEXITCODE; $pw = $null
        if ($rc -eq 0) { Write-Host 'Avvisi configurati: controllare che arrivi la mail di prova (anche nello spam).' -ForegroundColor Green }
        else { Write-Host "Errore negli avvisi (codice $rc). Si possono riconfigurare rilanciando lo script." -ForegroundColor Red }
    }
}

# --- 5. Primo backup ---
Write-Passo '5. Primo backup'
$avvia = $AvviaPrimoBackup.IsPresent
if (-not $avvia -and -not $Silenzioso) { $avvia = ((Read-Host 'Avviare adesso il primo backup in background? (s/n)') -eq 's') }
if ($avvia) {
    Start-ScheduledTask -TaskName $nomeTask
    Write-Host "Avviato. Avanzamento nel log: $env:LOCALAPPDATA\kopia\backup-s3\" -ForegroundColor Green
} else {
    Write-Host 'Partira'' al prossimo orario o blocco schermo.'
}
Write-Host ''
Write-Host 'Ricordarsi: chiudere e riaprire KopiaUI per vedere il nuovo repository.' -ForegroundColor Yellow
if (-not $Silenzioso) { Read-Host 'Invio per chiudere' }
