#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_services_auto.ps1
# DESCRIPTION : Liste les services Windows en démarrage automatique qui ne
#               tournent pas, sans les faux positifs habituels : services à
#               déclencheur (trigger start) arrêtés par conception, démarrage
#               différé pendant les minutes qui suivent le boot, et services
#               connus pour s'arrêter d'eux-mêmes une fois leur travail fait
# USAGE       : check_services_auto.ps1 [-Exclure <regex>] [-Inclure <regex>]
#               [-SansExclusionsDefaut] [-DelaiBoot <minutes>]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Le contrôle « tous les services automatiques démarrés » des plugins
# classiques est inutilisable tel quel : sur un Windows récent, une dizaine de
# services Auto sont arrêtés en permanence sans aucun défaut. Trois familles :
#   - services à déclencheur (clé TriggerInfo) : Windows les lance sur un
#     événement et les arrête quand ils sont inactifs (sppsvc, CDPSvc...) ;
#   - démarrage différé (DelayedAutostart) : encore arrêtés pendant les deux
#     minutes qui suivent le démarrage ;
#   - services de mise à jour qui s'arrêtent après leur passage (Google
#     Update, Edge Update, RemoteRegistry...) : liste par défaut ci-dessous.
# Ce qui reste est un vrai service planté ou arrêté à la main : CRITICAL,
# sans zone intermédiaire.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_services_auto.ps1
#
#   En ignorant en plus un service applicatif arrêté volontairement :
#   .\check_services_auto.ps1 -Exclure '^MonAppliBatch$'
#
#   Seulement les services SQL Server :
#   .\check_services_auto.ps1 -Inclure '^(MSSQL|SQLAgent)'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_services_auto = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_services_auto.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_services_auto
# =============================================================================

param(
    [string]$Exclure  = '',
    [string]$Inclure  = '',
    [switch]$SansExclusionsDefaut,
    [int]$DelaiBoot   = 10
)

Set-StrictMode -Version 2.0

# Sur un Windows en locale francaise, {0:F2} produit « 6583,42 » : la virgule
# decimale casse le parsing de la perfdata cote broker
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ETAT_OK       = 0
$ETAT_CRITICAL = 2
$ETAT_INCONNU  = 3

# Services Auto qui s'arretent d'eux-memes apres leur passage
$EXCLUSIONS_DEFAUT = '^(gupdate|gupdatem|edgeupdate|edgeupdatem|MicrosoftEdgeElevationService|GoogleUpdater.*|RemoteRegistry|sppsvc|MapsBroker|TrustedInstaller|tiledatamodelsvc|clr_optimization_.*|wuauserv|BITS|UsoSvc|WaaSMedicSvc|ShellHWDetection|sysmain|CDPSvc|OneSyncSvc.*|CDPUserSvc.*|WpnUserService.*|DoSvc|Intel.*Update.*)$'

# Ecrit la sortie au format Nagios puis termine avec le code correspondant
function Write-Sortie {
    param([int]$Code, [string]$Ligne, [string]$Perfdata = '', [string[]]$Detail = @())

    $sortie = $Ligne
    if ($Perfdata -ne '') { $sortie = "$Ligne | $Perfdata" }
    Write-Output $sortie
    foreach ($d in $Detail) { Write-Output $d }
    exit $Code
}

try {
    $services = @(Get-CimInstance -ClassName Win32_Service -Filter "StartMode='Auto'" -ErrorAction Stop)
} catch {
    Write-Sortie -Code $ETAT_INCONNU -Ligne ("UNKNOWN - Lecture des services impossible : {0}" -f $_.Exception.Message)
}

$demarrage = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
$minutesDepuisBoot = ((Get-Date) - $demarrage).TotalMinutes

$arretes = New-Object System.Collections.ArrayList
$ignores = 0
foreach ($s in $services) {
    if ($Inclure -ne '' -and $s.Name -notmatch $Inclure) { continue }
    if ($s.State -eq 'Running') { continue }
    if (-not $SansExclusionsDefaut -and $s.Name -match $EXCLUSIONS_DEFAUT) { $ignores++; continue }
    if ($Exclure -ne '' -and ($s.Name -match $Exclure -or $s.DisplayName -match $Exclure)) { $ignores++; continue }

    $cle = "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)"
    if (Test-Path -LiteralPath "$cle\TriggerInfo") { $ignores++; continue }
    $differe = (Get-ItemProperty -LiteralPath $cle -Name DelayedAutostart -ErrorAction SilentlyContinue)
    if ($differe -and $differe.DelayedAutostart -eq 1 -and $minutesDepuisBoot -lt $DelaiBoot) { $ignores++; continue }

    [void]$arretes.Add(('{0} ({1}, {2}, code {3})' -f $s.Name, $s.DisplayName, $s.State, $s.ExitCode))
}

$total = $services.Count
$nb = $arretes.Count
$perfdata = "'services_arretes'=$nb;;1;0 'services_auto'=$total;;;0 'ignores'=$ignores;;;0"

if ($nb -gt 0) {
    $noms = ($arretes | ForEach-Object { ($_ -split ' ')[0] }) -join ', '
    Write-Sortie -Code $ETAT_CRITICAL -Ligne "CRITICAL - $nb service(s) automatique(s) arrete(s) : $noms" -Perfdata $perfdata -Detail @($arretes)
}

Write-Sortie -Code $ETAT_OK -Ligne "OK - $total services automatiques, tous demarres ($ignores arret(s) normal(aux) ignore(s))" -Perfdata $perfdata
