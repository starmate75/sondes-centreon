#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_latence_disque_windows.ps1
# Description : Mesure la latence réelle des disques d'un serveur Windows en
#               lecture et en écriture, et la file d'attente
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_latence_disque_windows.ps1 [-Warning <n>]
#               [-Critical <n>] [-Secondes <n>] [-Operations <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le « taux d'activité » d'un disque ne dit rien sur une baie ou un SSD : à 100
# %, ils peuvent servir dix fois plus. Ce qui se ressent est le temps que met
# chaque lecture. Au-delà de 25 ms, les utilisateurs d'une base de données
# appellent.
#
# Contrôles :
#   - latence moyenne en lecture ou en écriture ≥ -Warning / -Critical ms
#     (défaut 25 / 100), pour un disque faisant au moins -Operations par
#     seconde
#   - disque presque inactif : mesuré, non jugé
#
# Paramètres :
#   -Warning : Latence moyenne avant WARNING, en ms (défaut 25)
#   -Critical : Latence moyenne avant CRITICAL, en ms (défaut 100)
#   -Secondes : Durée de la mesure, en secondes (défaut 10)
#   -Operations : Opérations par seconde en dessous desquelles un disque n'est
#       pas jugé (défaut 5)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_latence_disque_windows.ps1
#
#   Base de données sur SSD :
#   .\check_latence_disque_windows.ps1 -Warning 10 -Critical 30
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_latence_disque_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_latence_disque_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_latence_disque_windows
# =============================================================================

param(
    [double]$Warning = 25,
    [double]$Critical = 100,
    [int]$Secondes = 10,
    [double]$Operations = 5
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
$prefixe = 'Latence des disques'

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

$classe = 'Win32_PerfRawData_PerfDisk_LogicalDisk'
$avant = @{}; foreach ($d in Get-CimInstance -ClassName $classe) { $avant[$d.Name] = $d }
Start-Sleep -Seconds $Secondes
$pire = 0; $pireNom = ''; $nb = 0
foreach ($d in Get-CimInstance -ClassName $classe) {
    if ($d.Name -eq '_Total' -or $d.Name -like 'HarddiskVolume*' -or -not $avant.ContainsKey($d.Name)) { continue }
    $a = $avant[$d.Name]; $nb++; $frequence = [double]$d.Frequency_PerfTime; $temps = ([double]$d.Timestamp_PerfTime - [double]$a.Timestamp_PerfTime) / $frequence
    foreach ($sens in @(@('lecture', 'AvgDisksecPerRead', 'AvgDisksecPerRead_Base'), @('ecriture', 'AvgDisksecPerWrite', 'AvgDisksecPerWrite_Base'))) {
        $n = [double]$d.($sens[2]) - [double]$a.($sens[2]); $t = [double]$d.($sens[1]) - [double]$a.($sens[1])
        # Compteurs sur 32 bits : ils repassent par zero sur un serveur charge
        if ($n -lt 0) { $n += 4294967296 }
        if ($t -lt 0) { $t += 4294967296 }
        $ms = 0; if ($n -gt 0) { $ms = [math]::Round($t / $frequence / $n * 1000, 2) }
        $debit = [math]::Round($n / $temps, 1)
        if ($debit -ge $Operations) {
            Compare-Seuil $ms $Warning $Critical "$($d.Name) : $ms ms par $($sens[0]), $debit par seconde"
            if ($ms -gt $pire) { $pire = $ms; $pireNom = "$($d.Name) en $($sens[0])" }
        }
        Add-Mesure "$($sens[0])_$($d.Name)" $ms 'ms' $Warning $Critical
    }
}
if ($nb -eq 0) { Stop-Inconnu 'aucun compteur de disque lisible' }
if ($pireNom) { Write-Conclusion "$nb volume(s) mesures sur $Secondes s, au plus $pire ms ($pireNom)" }
Write-Conclusion "$nb volume(s) mesures sur $Secondes s, presque inactifs"
