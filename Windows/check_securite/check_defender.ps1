#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_defender.ps1
# DESCRIPTION : Vérifie Microsoft Defender Antivirus : service et protection
#               en temps réel actifs, âge des signatures, menaces actives ou
#               non traitées, et reconnaît le mode passif quand un antivirus
#               tiers (EDR) a la main
# USAGE       : check_defender.ps1 [-Warning <jours>] [-Critical <jours>]
#               [-Heures <n>] [-ExigerActif]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Contrôles :
#   - service antivirus ou protection en temps réel désactivé → CRITICAL
#   - menace active ou détection non remédiée sur -Heures     → CRITICAL
#   - signatures plus vieilles que -Warning / -Critical jours → WARNING / CRITICAL
#     (défaut 3 / 7 : Defender publie plusieurs signatures par jour, trois
#     jours sans mise à jour signent une chaîne cassée, proxy ou WSUS)
# Mode passif : quand un EDR tiers (SentinelOne, CrowdStrike...) est
# installé, Defender passe en « Passive Mode » ou « EDR Block Mode » et sa
# protection en temps réel est coupée par conception. La sonde le reconnaît
# et rend OK en le disant, sauf -ExigerActif. Mode « Not running » ou
# Defender absent → CRITICAL, sauf présence d'un antivirus tiers déclaré au
# Centre de sécurité (postes uniquement, l'espace SecurityCenter2 n'existe
# pas sur Windows Server).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_defender.ps1
#
#   Défenseur obligatoirement actif, menaces des 72 dernières heures :
#   .\check_defender.ps1 -ExigerActif -Heures 72
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_defender = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_defender.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_defender
# =============================================================================

param(
    [int]$Warning  = 3,
    [int]$Critical = 7,
    [int]$Heures   = 24,
    [switch]$ExigerActif
)

Set-StrictMode -Version 2.0
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ETAT_OK       = 0
$ETAT_WARNING  = 1
$ETAT_CRITICAL = 2
$ETAT_INCONNU  = 3

# Ecrit la sortie au format Nagios puis termine avec le code correspondant
function Write-Sortie {
    param([int]$Code, [string]$Ligne, [string]$Perfdata = '', [string[]]$Detail = @())

    $sortie = $Ligne
    if ($Perfdata -ne '') { $sortie = "$Ligne | $Perfdata" }
    Write-Output $sortie
    foreach ($d in $Detail) { Write-Output $d }
    exit $Code
}

# Antivirus tiers declare au Centre de securite (postes de travail seulement)
function Get-AntivirusTiers {
    $produits = Get-CimInstance -Namespace 'root\SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue |
        Where-Object { $_.displayName -notmatch 'Defender' }
    if ($produits) { return (($produits | ForEach-Object { $_.displayName }) -join ', ') }
    return ''
}

try {
    $statut = Get-MpComputerStatus -ErrorAction Stop
} catch {
    $tiers = Get-AntivirusTiers
    if ($tiers -ne '' -and -not $ExigerActif) {
        Write-Sortie -Code $ETAT_OK -Ligne "OK - Defender absent ou arrete, antivirus tiers actif : $tiers"
    }
    Write-Sortie -Code $ETAT_CRITICAL -Ligne ("CRITICAL - Defender injoignable et aucun antivirus tiers : {0}" -f $_.Exception.Message)
}

$mode = ''
if ($statut.PSObject.Properties['AMRunningMode']) { $mode = [string]$statut.AMRunningMode }
$age = [int]$statut.AntivirusSignatureAge
$perfdata = "'age_signatures'=${age}d;$Warning;$Critical;0 'temps_reel'=$([int][bool]$statut.RealTimeProtectionEnabled);;;0;1"

if ($mode -match 'Passive|EDR Block' -and -not $ExigerActif) {
    $tiers = Get-AntivirusTiers
    $texte = "OK - Defender en mode passif ($mode), protection assuree par un antivirus tiers"
    if ($tiers -ne '') { $texte += " : $tiers" }
    Write-Sortie -Code $ETAT_OK -Ligne $texte -Perfdata $perfdata
}

$code = $ETAT_OK
$problemes = @()
$detail = @()
# Eleve le code courant au niveau donne et memorise le probleme
function Add-Probleme {
    param([int]$Niveau, [string]$Texte)
    if ($Niveau -gt $script:code) { $script:code = $Niveau }
    $script:problemes += $Texte
}

if ($mode -match 'Not running') { Add-Probleme $ETAT_CRITICAL "Defender arrete (mode $mode)" }
if (-not $statut.AMServiceEnabled) { Add-Probleme $ETAT_CRITICAL 'service antimalware desactive' }
if (-not $statut.AntivirusEnabled) { Add-Probleme $ETAT_CRITICAL 'antivirus desactive' }
if (-not $statut.RealTimeProtectionEnabled) { Add-Probleme $ETAT_CRITICAL 'protection en temps reel desactivee' }

if ($age -ge $Critical) {
    Add-Probleme $ETAT_CRITICAL "signatures vieilles de $age jours"
} elseif ($age -ge $Warning) {
    Add-Probleme $ETAT_WARNING "signatures vieilles de $age jours"
}

$actives = @(Get-MpThreat -ErrorAction SilentlyContinue | Where-Object { $_.IsActive })
$depuis = (Get-Date).AddHours(-$Heures)
$nonTraitees = @(Get-MpThreatDetection -ErrorAction SilentlyContinue |
    Where-Object { $_.InitialDetectionTime -ge $depuis -and -not $_.ActionSuccess })
foreach ($m in $actives) { $detail += ('Menace active : {0}' -f $m.ThreatName) }
foreach ($d in $nonTraitees) { $detail += ('Detection non remediee le {0:dd/MM HH:mm} : {1}' -f $d.InitialDetectionTime, (@($d.Resources) -join ' ')) }
if ($actives.Count -gt 0) { Add-Probleme $ETAT_CRITICAL "$($actives.Count) menace(s) active(s)" }
if ($nonTraitees.Count -gt 0) { Add-Probleme $ETAT_CRITICAL "$($nonTraitees.Count) detection(s) non remediee(s) en $Heures h" }

$perfdata += " 'menaces_actives'=$($actives.Count);;1;0 'detections_non_traitees'=$($nonTraitees.Count);;1;0"
$detail += ('Signatures {0}, moteur {1}, mode {2}' -f $statut.AntivirusSignatureVersion, $statut.AMEngineVersion, $mode)

if ($code -ne $ETAT_OK) {
    $etiquette = @{ 1 = 'WARNING'; 2 = 'CRITICAL' }[$code]
    Write-Sortie -Code $code -Ligne ('{0} - Defender : {1}' -f $etiquette, ($problemes -join ' / ')) -Perfdata $perfdata -Detail $detail
}
Write-Sortie -Code $ETAT_OK -Ligne "OK - Defender actif, temps reel en service, signatures de $age jour(s), aucune menace" -Perfdata $perfdata -Detail $detail
