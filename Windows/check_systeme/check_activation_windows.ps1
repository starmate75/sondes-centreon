#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_activation_windows.ps1
# Description : Vérifie l'activation de Windows et l'échéance d'une licence
#               temporaire, d'évaluation ou obtenue d'un serveur KMS
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_activation_windows.ps1 [-Warning <n>] [-Critical <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un serveur installé en version d'évaluation s'éteint toutes les heures une
# fois les 180 jours passés, sans autre explication qu'une ligne dans le
# journal. Une licence KMS, elle, se renouvelle tous les sept jours et tient
# six mois : si le compteur descend, le serveur KMS n'est plus joint.
#
# Contrôles :
#   - Windows non activé, ou en période de grâce → CRITICAL / WARNING
#   - licence expirant sous -Warning / -Critical jours (défaut 30 / 7)
#   - licence permanente : OK
#
# Paramètres :
#   -Warning : Jours restants avant WARNING (défaut 30)
#   -Critical : Jours restants avant CRITICAL (défaut 7)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_activation_windows.ps1
#
#   Prévenir deux mois avant la fin d'une évaluation :
#   .\check_activation_windows.ps1 -Warning 60 -Critical 15
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_activation_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_activation_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_activation_windows
# =============================================================================

param(
    [double]$Warning = 30,
    [double]$Critical = 7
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
$prefixe = 'Activation'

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

$licence = Get-CimInstance -ClassName SoftwareLicensingProduct -Filter "ApplicationID = '55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" | Select-Object -First 1
if (-not $licence) { Stop-Inconnu 'aucune licence Windows installee' }
$etats = @{ 0 = 'non active'; 1 = 'active'; 2 = 'en periode de grace initiale'; 3 = 'en periode de grace, materiel change'; 4 = 'non authentique'; 5 = 'en mode notification, non active'; 6 = 'en periode de grace prolongee' }
$situation = [int]$licence.LicenseStatus; $minutes = [double]$licence.GracePeriodRemaining
$genre = 'permanente'
if ($licence.Description -match 'KMSCLIENT') { $genre = 'KMS' } elseif ($licence.Description -match 'EVAL') { $genre = 'evaluation' }
if ($situation -in 0, 4, 5) { Add-Probleme $ETAT_CRITICAL "Windows $($etats[$situation])" }
elseif ($situation -ne 1) { Add-Probleme $ETAT_WARNING "Windows $($etats[$situation])" }
$suite = ''
if ($minutes -gt 0) {
    $jours = [math]::Floor($minutes / 1440); $suite = ", $jours jour(s) restants"
    Compare-Seuil $jours $Warning $Critical "licence $genre expirant dans $jours j" -Minimum
    Add-Mesure 'jours_restants' $jours
}
Write-Conclusion "$($licence.Name) active, licence $genre$suite"
