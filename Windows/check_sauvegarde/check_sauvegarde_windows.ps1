#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_windows.ps1
# Description : Contrôle la Sauvegarde Windows Server : date et résultat de la
#               dernière sauvegarde, planification et nombre de versions
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_sauvegarde_windows.ps1 [-Warning <n>] [-Critical <n>]
#               [-Versions <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le disque de sauvegarde USB s'est débranché, et la dernière copie a trois
# mois. L'outil intégré à Windows n'envoie pas de message : il écrit dans son
# propre journal d'événements, que personne ne lit.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - aucune sauvegarde réussie → CRITICAL ; plus vieille que -Warning /
#     -Critical heures (défaut 26 / 50)
#   - dernière tentative en échec → CRITICAL, avec le code d'erreur
#   - aucune planification → WARNING ; moins de -Versions versions (défaut 1) →
#     WARNING
#
# Paramètres :
#   -Warning : Âge de la dernière sauvegarde réussie avant WARNING, en heures
#       (défaut 26)
#   -Critical : Âge de la dernière sauvegarde réussie avant CRITICAL, en heures
#       (défaut 50)
#   -Versions : Nombre minimal de versions conservées (défaut 1)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_sauvegarde_windows.ps1
#
#   Sauvegarde hebdomadaire :
#   .\check_sauvegarde_windows.ps1 -Warning 170 -Critical 340 -Versions 4
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_sauvegarde_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_sauvegarde_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_sauvegarde_windows
# =============================================================================

param(
    [double]$Warning = 26,
    [double]$Critical = 50,
    [double]$Versions = 1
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
$prefixe = 'Sauvegarde Windows'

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

# Met une durée en secondes sous forme lisible
function Format-Duree {
    param([double]$Secondes)
    if ($Secondes -ge 172800) { return "$([math]::Floor($Secondes / 86400)) j" }
    if ($Secondes -ge 7200) { return "$([math]::Floor($Secondes / 3600)) h" }
    if ($Secondes -ge 120) { return "$([math]::Floor($Secondes / 60)) min" }
    return "$([math]::Round($Secondes)) s"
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

if (-not (Get-Module -ListAvailable -Name WindowsServerBackup)) { Stop-Inconnu 'module WindowsServerBackup absent de ce serveur' }
Import-Module WindowsServerBackup -WarningAction SilentlyContinue

$resume = Get-WBSummary
$heures = -1
if ($resume.LastSuccessfulBackupTime -and $resume.LastSuccessfulBackupTime.Year -gt 2000) {
    $heures = [math]::Round(((Get-Date) - $resume.LastSuccessfulBackupTime).TotalHours, 1)
    Compare-Seuil $heures $Warning $Critical "derniere sauvegarde reussie il y a $(Format-Duree ($heures * 3600))"
} else { Add-Probleme $ETAT_CRITICAL 'aucune sauvegarde reussie' }
if ($resume.LastBackupTime -and $resume.LastBackupTime.Year -gt 2000 -and $resume.LastBackupResultHR -ne 0) {
    Add-Probleme $ETAT_CRITICAL ('derniere tentative en echec, code 0x{0:X8} {1}' -f [int64]$resume.LastBackupResultHR, "$($resume.LastBackupResultDetailedHR)")
}
$plan = Get-WBPolicy -ErrorAction SilentlyContinue
if (-not $plan) { Add-Probleme $ETAT_WARNING 'aucune sauvegarde planifiee' }
$nb = [int]$resume.NumberOfVersions
if ($nb -lt $Versions) { Add-Probleme $ETAT_WARNING "$nb version(s) conservee(s) pour $Versions attendue(s)" }
Add-Mesure 'versions' $nb
if ($heures -ge 0) { Add-Mesure 'age' ([math]::Round($heures * 3600)) 's' ($Warning * 3600) ($Critical * 3600) }
Write-Conclusion "derniere sauvegarde reussie il y a $(Format-Duree ($heures * 3600)), $nb version(s)"
