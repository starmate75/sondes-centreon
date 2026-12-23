#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_disques_windows.ps1
# Description : Mesure l'espace libre de tous les volumes d'un serveur Windows,
#               volumes montés dans un dossier compris, et leur état NTFS
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_disques_windows.ps1 [-Warning <n>] [-Critical <n>]
#               [-LibreWarning <n>] [-LibreCritical <n>] [-Exclure <texte>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un volume monté dans un dossier, sans lettre de lecteur, n'apparaît ni dans
# l'explorateur ni dans la plupart des sondes : c'est souvent celui des
# journaux d'une base de données. Et un volume marqué « à vérifier » attend un
# redémarrage pour lancer un chkdsk de plusieurs heures.
#
# Contrôles :
#   - occupation ≥ -Warning / -Critical % (défaut 85 / 95)
#   - avec -LibreWarning / -LibreCritical, le volume n'est signalé que s'il
#     passe aussi sous cet espace libre
#   - volume dont l'état n'est pas sain, ou marqué « à vérifier » (dirty bit) →
#     WARNING
#
# Paramètres :
#   -Warning : Occupation avant WARNING, en % (défaut 85)
#   -Critical : Occupation avant CRITICAL, en % (défaut 95)
#   -LibreWarning : Espace libre minimal avant WARNING, en Go, pour les gros
#       volumes (défaut : aucun)
#   -LibreCritical : Espace libre minimal avant CRITICAL, en Go (défaut :
#       aucun)
#   -Exclure : Volumes à ignorer, expression régulière sur la lettre, le
#       dossier ou le nom
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_disques_windows.ps1
#
#   Gros volumes, jugés sur l'espace restant :
#   .\check_disques_windows.ps1 -Warning 90 -Critical 95 -LibreWarning 50 -LibreCritical 20
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_disques_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_disques_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_disques_windows
# =============================================================================

param(
    [double]$Warning = 85,
    [double]$Critical = 95,
    [double]$LibreWarning = -1,
    [double]$LibreCritical = -1,
    [string]$Exclure = '^(System Reserved|Recovery|Réservé au système)$'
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
$prefixe = 'Disques'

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

# Met une taille en octets sous forme lisible
function Format-Taille {
    param([double]$Octets)
    $unites = 'o', 'Ko', 'Mo', 'Go', 'To', 'Po'; $i = 0
    while ($Octets -ge 1024 -and $i -lt 5) { $Octets /= 1024; $i++ }
    if ($i -eq 0) { return "$Octets o" }
    return ('{0:N1} {1}' -f $Octets, $unites[$i]) -replace ',', ''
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

$volumes = @(Get-CimInstance -ClassName Win32_Volume -Filter 'DriveType = 3' | Where-Object { $_.Capacity -gt 0 })
if ($volumes.Count -eq 0) { Stop-Inconnu 'aucun volume local lisible' }
$total = 0; $pire = 0; $pireNom = ''
foreach ($v in $volumes | Sort-Object Name) {
    $nom = "$($v.Name)".TrimEnd('\')
    # Un volume sans lettre ni dossier porte un nom interne illisible : reserve systeme, recuperation
    if ($nom -like '\\?\*') { continue }
    if ($Exclure -and ($nom -match $Exclure -or "$($v.Label)" -match $Exclure)) { continue }
    $total++
    $part = [math]::Round(($v.Capacity - $v.FreeSpace) * 100 / $v.Capacity, 1)
    if ($part -gt $pire) { $pire = $part; $pireNom = $nom }
    $libre = $v.FreeSpace / 1GB; $w = $Warning; $c = $Critical
    if ($LibreWarning -ge 0 -and $libre -ge $LibreWarning) { $w = -1 }
    if ($LibreCritical -ge 0 -and $libre -ge $LibreCritical) { $c = -1 }
    Compare-Seuil $part $w $c "$nom occupe a $part %, $(Format-Taille $v.FreeSpace) libres"
    if ($v.DirtyBitSet) { Add-Probleme $ETAT_WARNING "$nom marque a verifier, chkdsk au prochain demarrage" }
    Add-Mesure "occupation_$nom" $part '%' $Warning $Critical
}
foreach ($v in @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 'Fixed' -and "$($_.HealthStatus)" -notin 'Healthy', '' })) {
    Add-Probleme $ETAT_WARNING "volume $($v.DriveLetter) $($v.FileSystemLabel) en etat $($v.HealthStatus) ($($v.OperationalStatus))"
}
Write-Conclusion "$total volume(s), le plus rempli a $pire % ($pireNom)"
