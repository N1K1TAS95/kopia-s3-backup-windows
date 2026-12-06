# Backup del PC su AWS S3 con Kopia - script uguale per tutti i PC Windows.
# Lo lancia l'attivita' pianificata "Kopia backup S3" (utente del PC, privilegi elevati -> shadow copy VSS,
# cosi' i PST si leggono anche con Outlook aperto). Avvisi email: profilo notifiche di Kopia.
# Cartelle da salvare e impostazioni: profilo.json, nella stessa cartella di questo script.
# Log mensili in %LOCALAPPDATA%\kopia\backup-s3\ (ultimi 6 mesi).
# Codici di uscita: 0 ok, 2 backup fatto ma cartella mancante, 3 configurazione, 99 errore di avvio.

$cfg    = Join-Path $env:APPDATA 'kopia\repository-s3.config'
$profiloPath = Join-Path $PSScriptRoot 'profilo.json'
$logDir = Join-Path $env:LOCALAPPDATA 'kopia\backup-s3'

New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir ('backup-{0:yyyy-MM}.log' -f (Get-Date))
Get-ChildItem $logDir -Filter 'backup-*.log' | Sort-Object Name -Descending | Select-Object -Skip 6 | Remove-Item -Force
function Write-Log([string]$msg) { Add-Content -Path $log -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $msg) -Encoding UTF8 }

# Profilo
if (-not (Test-Path $profiloPath)) { Write-Log "ERRORE: manca $profiloPath"; Write-Log '===== fine, codice 3 ====='; exit 3 }
try { $profilo = Get-Content -Raw -Encoding UTF8 $profiloPath | ConvertFrom-Json }
catch { Write-Log "ERRORE: profilo.json non valido: $_"; Write-Log '===== fine, codice 3 ====='; exit 3 }

$minutiMinimi = 45   # salta il giro se l'ultimo riuscito e' finito da meno di questi minuti
if ($profilo.minutiMinimi -ne $null) { $minutiMinimi = [int]$profilo.minutiMinimi }

# Avvii ravvicinati (blocco schermo / disconnessione RDP poco dopo un altro giro)
$stamp = Join-Path $logDir 'ultimo-ok.txt'
if ((Test-Path $stamp) -and ((Get-Date) - (Get-Item $stamp).LastWriteTime).TotalMinutes -lt $minutiMinimi) {
    Write-Log "saltato: ultimo backup riuscito alle $((Get-Item $stamp).LastWriteTime.ToString('HH:mm'))"
    exit 0
}

$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Log "===== inizio (utente: $env:USERNAME, privilegi elevati: $elevated) ====="

# Controlli
$kopia = @(
    "$env:ProgramFiles\KopiaUI\resources\server\kopia.exe"
    "$env:LOCALAPPDATA\Programs\KopiaUI\resources\server\kopia.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $kopia)            { Write-Log 'ERRORE: kopia.exe non trovato (KopiaUI non installato?)'; Write-Log '===== fine, codice 3 ====='; exit 3 }
if (-not (Test-Path $cfg))  { Write-Log "ERRORE: manca $cfg (repository non creato?)";              Write-Log '===== fine, codice 3 ====='; exit 3 }

$sources = @()
$mancanti = 0
foreach ($riga in @($profilo.sorgenti)) {
    if (-not $riga) { continue }
    $p = [Environment]::ExpandEnvironmentVariables(([string]$riga).Trim()).TrimEnd('\')
    if (-not $p) { continue }
    # Solo percorsi assoluti e senza virgolette: un valore tipo "-x" o con " verrebbe preso da Kopia come opzione.
    if ($p.Contains('"') -or -not [IO.Path]::IsPathRooted($p)) { Write-Log "ATTENZIONE: percorso non valido, saltato: $p"; $mancanti++; continue }
    if (Test-Path -LiteralPath $p) { $sources += $p }
    else { Write-Log "ATTENZIONE: cartella non trovata, saltata: $p"; $mancanti++ }
}
if ($sources.Count -eq 0) { Write-Log 'ERRORE: nessuna cartella valida in "sorgenti" di profilo.json'; Write-Log '===== fine, codice 3 ====='; exit 3 }

# Snapshot
$out = [IO.Path]::GetTempFileName()
$err = [IO.Path]::GetTempFileName()
$argList = @("--config-file=`"$cfg`"", 'snapshot', 'create', '--no-progress') + ($sources | ForEach-Object { "`"$_`"" })
try {
    $p = Start-Process -FilePath $kopia -ArgumentList $argList -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $out -RedirectStandardError $err
    $rc = $p.ExitCode
} catch {
    Write-Log "ERRORE nell'avvio di Kopia: $_"
    $rc = 99
}
foreach ($f in $out, $err) {
    if (Test-Path $f) { Get-Content $f | Add-Content -Path $log -Encoding UTF8; Remove-Item $f -Force }
}

if ($rc -eq 0) { Set-Content -Path $stamp -Value (Get-Date -Format s) }
if ($rc -eq 0 -and $mancanti -gt 0) { $rc = 2 }   # backup fatto, ma qualche cartella dell'elenco non esiste
Write-Log "===== fine, codice $rc ====="
exit $rc
