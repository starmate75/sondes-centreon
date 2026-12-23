#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_memoire_windows.ps1
# Description : Mesure la mémoire d'un serveur Windows : mémoire disponible,
#               mémoire promise (commit), réserve non paginée, et nomme les
#               processus les plus gourmands
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_memoire_windows.ps1 [-Warning <n>] [-Critical <n>]
#               [-PromiseWarning <n>] [-PromiseCritical <n>] [-Reserve <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Windows peut refuser de la mémoire à un programme alors qu'il en reste : ce
# qui compte est la mémoire promise, comparée à la mémoire physique plus le
# fichier d'échange. À la limite, les programmes tombent un par un, avec des
# erreurs qui ne parlent jamais de mémoire.
#
# Une réserve non paginée qui grossit sans fin trahit un pilote qui fuit ; seul
# un redémarrage la rend.
#
# Contrôles :
#   - mémoire physique occupée ≥ -Warning / -Critical % (défaut 85 / 95), avec
#     les trois premiers processus
#   - mémoire promise ≥ -PromiseWarning / -PromiseCritical % de la limite
#     (défaut 85 / 95)
#   - réserve non paginée ≥ -Reserve % de la mémoire physique (défaut 15) →
#     WARNING
#
# Paramètres :
#   -Warning : Mémoire physique occupée avant WARNING, en % (défaut 85)
#   -Critical : Mémoire physique occupée avant CRITICAL, en % (défaut 95)
#   -PromiseWarning : Mémoire promise avant WARNING, en % de la limite (défaut
#       85)
#   -PromiseCritical : Mémoire promise avant CRITICAL, en % de la limite
#       (défaut 95)
#   -Reserve : Réserve non paginée avant WARNING, en % de la mémoire physique
#       (défaut 15)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_memoire_windows.ps1
#
#   Serveur de base de données, qui prend tout par conception :
#   .\check_memoire_windows.ps1 -Warning 97 -Critical 99
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_memoire_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_memoire_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_memoire_windows
# =============================================================================

param(
    [double]$Warning = 85,
    [double]$Critical = 95,
    [double]$PromiseWarning = 85,
    [double]$PromiseCritical = 95,
    [double]$Reserve = 15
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
$prefixe = 'Memoire'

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

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$perf = Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Memory
$physique = [double]$os.TotalVisibleMemorySize * 1KB; $libre = [double]$perf.AvailableBytes
$part = [math]::Round(($physique - $libre) * 100 / $physique, 1)
$promise = [math]::Round([double]$perf.CommittedBytes * 100 / [double]$perf.CommitLimit, 1)
$reservePart = [math]::Round([double]$perf.PoolNonpagedBytes * 100 / $physique, 1)
$premiers = @(Get-Process | Group-Object ProcessName | ForEach-Object { New-Object PSObject -Property @{ Nom = $_.Name; Octets = ($_.Group | Measure-Object PrivateMemorySize64 -Sum).Sum } } | Sort-Object Octets -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Nom) $(Format-Taille $_.Octets)" }) -join ', '
Compare-Seuil $part $Warning $Critical "memoire occupee a $part % : $premiers"
Compare-Seuil $promise $PromiseWarning $PromiseCritical "memoire promise a $promise % de la limite ($(Format-Taille $perf.CommitLimit)) : $premiers"
Compare-Seuil $reservePart $Reserve -1 "reserve non paginee de $(Format-Taille $perf.PoolNonpagedBytes) ($reservePart % de la memoire), pilote qui fuit ?"
Add-Mesure 'memoire_occupee' $part '%' $Warning $Critical
Add-Mesure 'memoire_disponible' ([math]::Round($libre)) 'B'
Add-Mesure 'memoire_promise' $promise '%' $PromiseWarning $PromiseCritical
Add-Mesure 'reserve_non_paginee' $perf.PoolNonpagedBytes 'B'
Write-Conclusion "$part % occupes sur $(Format-Taille $physique), promise a $promise %, en tete : $premiers"
