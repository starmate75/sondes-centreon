#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cpu_windows.ps1
# Description : Mesure l'occupation du processeur d'un serveur Windows sur
#               plusieurs secondes, sa file d'attente, et nomme les processus
#               responsables
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_cpu_windows.ps1 [-Warning <n>] [-Critical <n>]
#               [-File <n>] [-Secondes <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un instantané du processeur ne veut rien dire : une seconde à 100 % est
# normale. La sonde fait une moyenne, et si le seuil est franchi, elle donne
# les trois processus qui ont le plus consommé pendant la mesure, pas ceux qui
# ont le plus consommé depuis le démarrage.
#
# Contrôles :
#   - occupation moyenne sur -Secondes ≥ -Warning / -Critical % (défaut 85 /
#     95), avec les trois premiers processus
#   - file d'attente ≥ -File par cœur (défaut 4) → WARNING
#
# Paramètres :
#   -Warning : Occupation avant WARNING, en % (défaut 85)
#   -Critical : Occupation avant CRITICAL, en % (défaut 95)
#   -File : Processus en attente par cœur avant WARNING (défaut 4)
#   -Secondes : Durée de la mesure, en secondes (défaut 10)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_cpu_windows.ps1
#
#   Serveur de calcul, mesure longue :
#   .\check_cpu_windows.ps1 -Secondes 30 -Warning 95 -Critical 99
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_cpu_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_cpu_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_cpu_windows
# =============================================================================

param(
    [double]$Warning = 85,
    [double]$Critical = 95,
    [double]$File = 4,
    [int]$Secondes = 10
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
$prefixe = 'Processeur'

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

$coeurs = [Environment]::ProcessorCount
# Les compteurs bruts de WMI ne changent pas de nom avec la langue du systeme, contrairement a Get-Counter
function Read-Compteur {
    $p = Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Processor -Filter "Name = '_Total'"
    $t = @{}
    foreach ($x in Get-Process) { try { $t["$($x.Id)"] = @($x.ProcessName, $x.TotalProcessorTime.TotalMilliseconds) } catch { continue } }
    return @{ Repos = [double]$p.PercentProcessorTime; Temps = [double]$p.Timestamp_Sys100NS; Processus = $t; Heure = [DateTime]::UtcNow }
}
$avant = Read-Compteur
$files = @()
for ($i = 0; $i -lt $Secondes; $i++) { Start-Sleep -Milliseconds 950; $files += [double](Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_System).ProcessorQueueLength }
$apres = Read-Compteur
$ecart = $apres.Temps - $avant.Temps
if ($ecart -le 0) { Stop-Inconnu 'compteurs du processeur figes' }
$part = [math]::Round([math]::Max(0, 100 - ($apres.Repos - $avant.Repos) * 100 / $ecart), 1)
$attente = [math]::Round(($files | Measure-Object -Average).Average / $coeurs, 2)
$duree = ($apres.Heure - $avant.Heure).TotalMilliseconds * $coeurs
$premiers = @($apres.Processus.Keys | Where-Object { $_ -ne '0' -and $avant.Processus.ContainsKey($_) } | ForEach-Object {
    New-Object PSObject -Property @{ Nom = $apres.Processus[$_][0]; Part = [math]::Round(($apres.Processus[$_][1] - $avant.Processus[$_][1]) * 100 / $duree, 1) }
} | Sort-Object Part -Descending | Select-Object -First 3 | Where-Object { $_.Part -gt 0 } | ForEach-Object { "$($_.Nom) $($_.Part) %" }) -join ', '
Compare-Seuil $part $Warning $Critical "processeur a $part % sur $Secondes s : $premiers"
Compare-Seuil $attente $File -1 "$attente processus en attente par coeur"
Add-Mesure 'occupation' $part '%' $Warning $Critical
Add-Mesure 'file_par_coeur' $attente '' $File
Write-Conclusion "processeur a $part % sur $Secondes s, $coeurs coeur(s), en tete : $premiers"
