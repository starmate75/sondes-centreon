#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_impression_windows.ps1
# Description : Surveille un serveur d'impression Windows : spouleur,
#               imprimantes en erreur et travaux bloqués
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_impression_windows.ps1 [-Exclure <texte>] [-Age <n>]
#               [-Travaux <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un document corrompu en tête de file et tout le service attend derrière. Le
# spouleur est « démarré », l'imprimante est « prête » ; seul l'âge du plus
# vieux travail raconte ce qui se passe.
#
# Contrôles :
#   - spouleur arrêté → CRITICAL
#   - imprimante en erreur, hors ligne ou en pause → WARNING, avec son état
#   - travail en attente depuis plus de -Age minutes (défaut 30), ou en erreur
#     → WARNING
#   - travaux en attente ≥ -Travaux (défaut 50) → WARNING
#
# Paramètres :
#   -Exclure : Imprimantes à ignorer, expression régulière
#   -Age : Âge d'un travail en attente avant WARNING, en minutes (défaut 30)
#   -Travaux : Travaux en attente sur une imprimante avant WARNING (défaut 50)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_impression_windows.ps1
#
#   Grosses impressions de nuit :
#   .\check_impression_windows.ps1 -Age 240 -Exclure '^(Microsoft|Traceur)'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_impression_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_impression_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_impression_windows
# =============================================================================

param(
    [string]$Exclure = '^(Microsoft (Print to PDF|XPS Document Writer)|Fax|OneNote.*)$',
    [double]$Age = 30,
    [double]$Travaux = 50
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
$prefixe = 'Impression'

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

if (-not (Get-Module -ListAvailable -Name PrintManagement)) { Stop-Inconnu 'module PrintManagement absent de ce serveur' }
Import-Module PrintManagement -WarningAction SilentlyContinue

if ((Get-Service -Name Spooler).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'spouleur arrete'; Write-Conclusion '' }
$imprimantes = @(Get-Printer | Where-Object { -not $Exclure -or $_.Name -notmatch $Exclure })
$attente = 0; $plusVieux = 0
foreach ($i in $imprimantes) {
    $situation = "$($i.PrinterStatus)"
    if ($situation -notin 'Normal', 'Printing', 'Processing', 'Busy', 'PowerSave', 'WarmingUp', 'Initializing', 'Waiting', 'TonerLow', 'IOActive', '0') { Add-Probleme $ETAT_WARNING "imprimante $($i.Name) : $situation" }
    $enCours = @(Get-PrintJob -PrinterObject $i -ErrorAction SilentlyContinue)
    $attente += $enCours.Count
    Compare-Seuil $enCours.Count $Travaux -1 "$($i.Name) : $($enCours.Count) travaux en attente"
    if ($enCours.Count -eq 0) { continue }
    $enErreur = @($enCours | Where-Object { "$($_.JobStatus)" -match 'Error|Blocked|UserIntervention' })
    if ($enErreur.Count -gt 0) { Add-Probleme $ETAT_WARNING "$($i.Name) : $($enErreur.Count) travail(aux) en erreur, dont $($enErreur[0].DocumentName) de $($enErreur[0].UserName)" }
    $minutes = [math]::Floor(((Get-Date).ToUniversalTime() - ($enCours | Sort-Object SubmittedTime | Select-Object -First 1).SubmittedTime.ToUniversalTime()).TotalMinutes)
    if ($minutes -gt $plusVieux) { $plusVieux = $minutes }
    Compare-Seuil $minutes $Age -1 "$($i.Name) bloquee, plus vieux travail en attente depuis $(Format-Duree ($minutes * 60))"
}
Add-Mesure 'imprimantes' $imprimantes.Count
Add-Mesure 'travaux_en_attente' $attente
Add-Mesure 'attente_maximale' $plusVieux '' $Age
Write-Conclusion "$($imprimantes.Count) imprimante(s), $attente travail(aux) en attente"
