#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_disques_physiques_windows.ps1
# Description : Contrôle les disques physiques et les espaces de stockage de
#               Windows (Storage Spaces) : disque défaillant, redondance
#               perdue, usure et température
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_disques_physiques_windows.ps1 [-Usure <n>]
#               [-Temperature <n>] [-Pool <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un disque virtuel en miroir continue avec la moitié de ses données. Windows
# ne l'affiche que dans le gestionnaire de serveur, que personne n'ouvre, et la
# réparation ne part que s'il reste de la place dans le pool.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - disque physique en panne ou en alerte → CRITICAL / WARNING
#   - disque virtuel dégradé → CRITICAL ; en reconstruction → WARNING
#   - pool en lecture seule ou non sain → CRITICAL ; occupation ≥ -Pool %
#     (défaut 80) → WARNING
#   - usure ≥ -Usure % (défaut 80), température ≥ -Temperature °C (défaut 65) →
#     WARNING
#
# Paramètres :
#   -Usure : Usure d'un SSD avant WARNING, en % (défaut 80)
#   -Temperature : Température d'un disque avant WARNING, en °C (défaut 65)
#   -Pool : Occupation d'un pool de stockage avant WARNING, en % (défaut 80)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_disques_physiques_windows.ps1
#
#   Disques en baie bien ventilée :
#   .\check_disques_physiques_windows.ps1 -Temperature 50 -Usure 70
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_disques_physiques_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_disques_physiques_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_disques_physiques_windows
# =============================================================================

param(
    [double]$Usure = 80,
    [double]$Temperature = 65,
    [double]$Pool = 80
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ETAT_OK = 0
$ETAT_WARNING = 1
$ETAT_CRITICAL = 2
$ETAT_INCONNU = 3
$etat = $ETAT_OK
$problemes = @()
$mesures = @()
$prefixe = 'Disques physiques'

# Une erreur imprévue ne doit jamais passer pour un état sain
trap { Stop-Inconnu $_.Exception.Message }

# Retient un problème et élève l'état ; un CRITICAL passe avant un UNKNOWN
function Add-Probleme {
    param([int]$Niveau, [string]$Texte)
    $rang = @{ 0 = 0; 1 = 1; 3 = 2; 2 = 3 }
    if ($rang[$Niveau] -gt $rang[$script:etat]) { $script:etat = $Niveau }
    $script:problemes += New-Object PSObject -Property @{ Rang = $rang[$Niveau]; Texte = $Texte }
}

# Compare une valeur à ses seuils (-1 = pas de seuil) et signale le dépassement
function Compare-Seuil {
    param([double]$Valeur, [double]$Alerte, [double]$Critique, [string]$Texte, [switch]$Minimum)
    foreach ($s in @(@($ETAT_CRITICAL, $Critique), @($ETAT_WARNING, $Alerte))) {
        if ($s[1] -lt 0) { continue }
        if (($Minimum -and $Valeur -lt $s[1]) -or (-not $Minimum -and $Valeur -ge $s[1])) { Add-Probleme $s[0] "$Texte (seuil $($s[1]))"; return }
    }
}

# Ajoute une métrique : nom, valeur, unité, seuils (-1 = aucun)
function Add-Mesure {
    param([string]$Nom, $Valeur, [string]$Unite = '', [double]$Alerte = -1, [double]$Critique = -1)
    $w = ''; $c = ''
    if ($Alerte -ge 0) { $w = "$Alerte" }
    if ($Critique -ge 0) { $c = "$Critique" }
    $script:mesures += "'$Nom'=$Valeur$Unite;$w;$c;0"
}

# Termine en UNKNOWN : ce qui n'a pas pu être lu n'est pas sain
function Stop-Inconnu {
    param([string]$Texte)
    Write-Output ("UNKNOWN - ${prefixe} : " + ($Texte -replace '[\r\n|]+', ' '))
    exit $ETAT_INCONNU
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les métriques
function Write-Conclusion {
    param([string]$Nominal)
    $noms = @{ 0 = 'OK'; 1 = 'WARNING'; 2 = 'CRITICAL'; 3 = 'UNKNOWN' }
    $texte = $Nominal
    if ($problemes.Count -gt 0) {
        $tries = @(3, 2, 1, 0 | ForEach-Object { $r = $_; $problemes | Where-Object { $_.Rang -eq $r } } | ForEach-Object { $_.Texte })
        $texte = ($tries | Select-Object -First 10) -join ' / '
        if ($tries.Count -gt 10) { $texte += " / et $($tries.Count - 10) autre(s)" }
    }
    $sortie = "$($noms[$etat]) - ${prefixe} : " + ($texte -replace '[\r\n|]+', ' ')
    if ($mesures.Count -gt 0) { $sortie += ' | ' + ($mesures -join ' ') }
    Write-Output $sortie
    exit $etat
}

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

if (-not (Get-Module -ListAvailable -Name Storage)) { Stop-Inconnu 'module Storage absent de ce serveur' }
Import-Module Storage -WarningAction SilentlyContinue

$disques = @(Get-PhysicalDisk)
if ($disques.Count -eq 0) { Stop-Inconnu 'aucun disque physique visible' }
$chaudMax = 0; $useMax = 0
foreach ($d in $disques) {
    $nom = "$($d.FriendlyName)$(if ($d.SerialNumber) { ' ' + $d.SerialNumber.Trim() })"
    if ("$($d.HealthStatus)" -eq 'Unhealthy') { Add-Probleme $ETAT_CRITICAL "disque $nom en panne ($($d.OperationalStatus))" }
    elseif ("$($d.HealthStatus)" -eq 'Warning') { Add-Probleme $ETAT_WARNING "disque $nom en alerte ($($d.OperationalStatus))" }
    $r = $d | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
    if (-not $r) { continue }
    if ($r.Temperature -gt 0) { if ($r.Temperature -gt $chaudMax) { $chaudMax = $r.Temperature }; Compare-Seuil $r.Temperature $Temperature -1 "disque $nom a $($r.Temperature) C" }
    if ($null -ne $r.Wear) { if ($r.Wear -gt $useMax) { $useMax = $r.Wear }; Compare-Seuil $r.Wear $Usure -1 "disque $nom use a $($r.Wear) %" }
}
$virtuels = @(Get-VirtualDisk -ErrorAction SilentlyContinue)
foreach ($v in $virtuels) {
    if ("$($v.HealthStatus)" -eq 'Healthy') { continue }
    $niveau = $ETAT_CRITICAL; if ("$($v.OperationalStatus)" -match 'InService') { $niveau = $ETAT_WARNING }
    Add-Probleme $niveau "disque virtuel $($v.FriendlyName) : $($v.OperationalStatus) ($($v.ResiliencySettingName))"
}
$pools = @(Get-StoragePool -IsPrimordial $false -ErrorAction SilentlyContinue)
foreach ($p in $pools) {
    if ("$($p.HealthStatus)" -eq 'Unhealthy' -or $p.IsReadOnly) { Add-Probleme $ETAT_CRITICAL "pool $($p.FriendlyName) : $($p.OperationalStatus)$(if ($p.IsReadOnly) { ', lecture seule' })" }
    elseif ("$($p.HealthStatus)" -ne 'Healthy') { Add-Probleme $ETAT_WARNING "pool $($p.FriendlyName) : $($p.OperationalStatus)" }
    if ($p.Size -gt 0) { $part = [math]::Round([double]$p.AllocatedSize * 100 / [double]$p.Size); Compare-Seuil $part $Pool -1 "pool $($p.FriendlyName) attribue a $part %, sans place pour reparer" }
}
Add-Mesure 'disques' $disques.Count
Add-Mesure 'disques_virtuels' $virtuels.Count
if ($chaudMax -gt 0) { Add-Mesure 'temperature_maximale' $chaudMax 'C' $Temperature }
Add-Mesure 'usure_maximale' $useMax '%' $Usure
Write-Conclusion "$($disques.Count) disque(s) physique(s) sains, $($virtuels.Count) disque(s) virtuel(s) et $($pools.Count) pool(s)"
