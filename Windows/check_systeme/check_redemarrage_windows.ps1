#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_redemarrage_windows.ps1
# Description : Signale un serveur Windows qui attend un redémarrage, avec la
#               raison, ou qui n'a pas redémarré depuis trop longtemps
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_redemarrage_windows.ps1 [-Warning <n>] [-Critical <n>]
#               [-IgnorerRenommages] [-Recent <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Tant que le redémarrage n'a pas eu lieu, le correctif est installé mais la
# faille est ouverte, et la mise à jour suivante peut échouer. Windows l'écrit
# à cinq endroits différents du registre selon qui l'a demandé, et ne le dit
# qu'à celui qui ouvre une session.
#
# Contrôles :
#   - redémarrage attendu par les composants Windows, Windows Update, un
#     renommage de machine ou une entrée dans un domaine → WARNING
#   - fichiers à remplacer au prochain démarrage → WARNING, sauf avec
#     -IgnorerRenommages
#   - dernier démarrage plus vieux que -Warning / -Critical jours (défaut :
#     aucun)
#   - avec -Recent, démarrage récent → WARNING : le serveur vient de redémarrer
#
# Paramètres :
#   -Warning : Jours depuis le dernier démarrage avant WARNING (défaut : aucun)
#   -Critical : Jours depuis le dernier démarrage avant CRITICAL (défaut :
#       aucun)
#   -IgnorerRenommages : Ignorer les fichiers à renommer au démarrage, laissés
#       par bien des installeurs
#   -Recent : Signaler un démarrage de moins de ce nombre de minutes (défaut 0
#       : non)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_redemarrage_windows.ps1
#
#   Deux mois au plus entre deux redémarrages :
#   .\check_redemarrage_windows.ps1 -Warning 60 -Critical 120
#
#   Prévenir après un redémarrage :
#   .\check_redemarrage_windows.ps1 -Recent 15
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_redemarrage_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_redemarrage_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_redemarrage_windows
# =============================================================================

param(
    [double]$Warning = -1,
    [double]$Critical = -1,
    [switch]$IgnorerRenommages,
    [double]$Recent = 0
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
$prefixe = 'Redemarrage'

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

$raisons = @()
$base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
if (Test-Path "$base\Component Based Servicing\RebootPending") { $raisons += 'composants Windows' }
if (Test-Path "$base\Component Based Servicing\RebootInProgress") { $raisons += 'installation interrompue' }
if (Test-Path "$base\WindowsUpdate\Auto Update\RebootRequired") { $raisons += 'Windows Update' }
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\ServerManager\CurrentRebootAttempts') { $raisons += 'ajout de role' }
$noms = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName'
$actif = (Get-ItemProperty "$noms\ActiveComputerName").ComputerName; $voulu = (Get-ItemProperty "$noms\ComputerName").ComputerName
if ($actif -ne $voulu) { $raisons += "renommage de $actif en $voulu" }
$netlogon = Get-Item 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon' -ErrorAction SilentlyContinue
if ($netlogon -and ($netlogon.GetValueNames() -contains 'JoinDomain' -or $netlogon.GetValueNames() -contains 'AvoidSpnSet')) { $raisons += 'entree dans un domaine' }
if (-not $IgnorerRenommages) {
    $gestion = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    if ($gestion.PSObject.Properties['PendingFileRenameOperations']) {
        $fichiers = @($gestion.PendingFileRenameOperations | Where-Object { $_ -match '^(\*\d)?\\\?\?\\' })
        if ($fichiers.Count -gt 0) { $raisons += "$($fichiers.Count) fichier(s) a remplacer, dont $(Split-Path -Leaf ($fichiers[0] -replace '^(\*\d)?\\\?\?\\', ''))" }
    }
}
$depuis = ((Get-Date) - (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime).TotalSeconds
$jours = [math]::Round($depuis / 86400, 1)
if ($raisons.Count -gt 0) { Add-Probleme $ETAT_WARNING "redemarrage attendu : $($raisons -join ', ')" }
Compare-Seuil $jours $Warning $Critical "dernier demarrage il y a $(Format-Duree $depuis)"
if ($Recent -gt 0 -and $depuis -lt $Recent * 60) { Add-Probleme $ETAT_WARNING "serveur redemarre il y a $(Format-Duree $depuis)" }
Add-Mesure 'jours_de_marche' $jours '' $Warning $Critical
Add-Mesure 'raisons' $raisons.Count
Write-Conclusion "aucun redemarrage attendu, en marche depuis $(Format-Duree $depuis)"
