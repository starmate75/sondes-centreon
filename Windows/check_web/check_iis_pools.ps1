#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_iis_pools.ps1
# DESCRIPTION : Vérifie IIS : services W3SVC et WAS démarrés, pools
#               d'applications et sites arrêtés alors qu'ils sont configurés
#               pour démarrer automatiquement, et arrêts récents de pools par
#               la protection rapide contre les échecs (Rapid-Fail)
# USAGE       : check_iis_pools.ps1 [-Exclure <regex>] [-Minutes <n>]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Un pool d'applications IIS dont le processus w3wp plante cinq fois en cinq
# minutes est arrêté par la protection Rapid-Fail : le site répond alors
# « HTTP 503 Service Unavailable » à tous les clients, et ne redémarre jamais
# tout seul. Le service W3SVC, lui, reste démarré : une sonde de service ne
# voit rien.
#
# Les états sont lus par appcmd.exe en XML, indépendant de la langue et
# disponible sur toutes les versions d'IIS (le module WebAdministration
# manque sur les installations minimales). Un pool ou un site arrêté dont
# autoStart vaut false a été arrêté exprès : ignoré.
# L'événement WAS 5002 (pool désactivé après une série d'échecs) des -Minutes
# dernières minutes est remonté dans le détail, avec le pool concerné.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_iis_pools.ps1
#
#   En ignorant un pool de recette :
#   .\check_iis_pools.ps1 -Exclure '^Recette'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_iis_pools = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_iis_pools.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_iis_pools
# =============================================================================

param(
    [string]$Exclure = '',
    [int]$Minutes    = 60
)

Set-StrictMode -Version 2.0
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ETAT_OK       = 0
$ETAT_CRITICAL = 2
$ETAT_INCONNU  = 3

$APPCMD = Join-Path $env:windir 'System32\inetsrv\appcmd.exe'

# Ecrit la sortie au format Nagios puis termine avec le code correspondant
function Write-Sortie {
    param([int]$Code, [string]$Ligne, [string]$Perfdata = '', [string[]]$Detail = @())

    $sortie = $Ligne
    if ($Perfdata -ne '') { $sortie = "$Ligne | $Perfdata" }
    Write-Output $sortie
    foreach ($d in $Detail) { Write-Output $d }
    exit $Code
}

if (-not (Test-Path -LiteralPath $APPCMD)) {
    Write-Sortie -Code $ETAT_INCONNU -Ligne 'UNKNOWN - IIS absent (appcmd.exe introuvable)'
}

$problemes = @()
$detail = @()
foreach ($nom in @('WAS', 'W3SVC')) {
    $s = Get-Service -Name $nom -ErrorAction SilentlyContinue
    if (-not $s -or $s.Status -ne 'Running') { $problemes += "service $nom arrete" }
}

try {
    [xml]$pools = & $APPCMD list apppool /config /xml
    [xml]$sites = & $APPCMD list site /config /xml
} catch {
    Write-Sortie -Code $ETAT_INCONNU -Ligne ("UNKNOWN - appcmd en echec : {0}" -f $_.Exception.Message)
}

$poolsArretes = @()
$nbPools = 0
foreach ($p in @($pools.appcmd.APPPOOL)) {
    if (-not $p) { continue }
    $nom = $p.'APPPOOL.NAME'
    if ($Exclure -ne '' -and $nom -match $Exclure) { continue }
    $nbPools++
    $autoStart = $p.add.autoStart -ne 'false'
    if ($p.state -ne 'Started' -and $autoStart) { $poolsArretes += $nom }
}

$sitesArretes = @()
$nbSites = 0
foreach ($s in @($sites.appcmd.SITE)) {
    if (-not $s) { continue }
    $nom = $s.'SITE.NAME'
    if ($Exclure -ne '' -and $nom -match $Exclure) { continue }
    $nbSites++
    $autoStart = $true
    if ($s.site -and $s.site.serverAutoStart -eq 'false') { $autoStart = $false }
    if ($s.state -ne 'Started' -and $autoStart) { $sitesArretes += $nom }
}

if ($poolsArretes.Count -gt 0) { $problemes += ('pool(s) arrete(s) : {0}' -f ($poolsArretes -join ', ')) }
if ($sitesArretes.Count -gt 0) { $problemes += ('site(s) arrete(s) : {0}' -f ($sitesArretes -join ', ')) }

$filtre = @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WAS'; Id = 5002; StartTime = (Get-Date).AddMinutes(-$Minutes) }
$rapidFail = @(Get-WinEvent -FilterHashtable $filtre -ErrorAction SilentlyContinue)
foreach ($e in $rapidFail) {
    $detail += ('Rapid-Fail le {0:dd/MM HH:mm} : pool {1}' -f $e.TimeCreated, $e.Properties[0].Value)
}

$perfdata = "'pools'=$nbPools;;;0 'pools_arretes'=$($poolsArretes.Count);;1;0 'sites'=$nbSites;;;0 'sites_arretes'=$($sitesArretes.Count);;1;0 'rapid_fail'=$($rapidFail.Count);;;0"

if ($problemes.Count -gt 0) {
    Write-Sortie -Code $ETAT_CRITICAL -Ligne ('CRITICAL - IIS : {0}' -f ($problemes -join ' / ')) -Perfdata $perfdata -Detail $detail
}
Write-Sortie -Code $ETAT_OK -Ligne "OK - IIS : $nbPools pool(s) et $nbSites site(s) demarres" -Perfdata $perfdata -Detail $detail
