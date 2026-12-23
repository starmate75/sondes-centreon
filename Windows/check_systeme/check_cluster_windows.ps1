#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cluster_windows.ps1
# Description : Contrôle un cluster de basculement Windows : nœuds, quorum et
#               témoin, rôles arrêtés, réseaux et volumes partagés (CSV)
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_cluster_windows.ps1 [-Exclure <texte>] [-Warning <n>]
#               [-Critical <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un cluster à deux nœuds dont le témoin a disparu fonctionne très bien. Il
# s'arrêtera entièrement au prochain redémarrage d'un nœud, c'est-à-dire
# pendant la maintenance qui devait être sans coupure.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - nœud arrêté → CRITICAL ; en pause ou isolé → WARNING
#   - rôle en échec ou arrêté → CRITICAL ; partiellement en ligne → WARNING
#   - témoin de quorum hors ligne → CRITICAL ; absent avec un nombre pair de
#     nœuds → WARNING
#   - réseau du cluster en panne → WARNING
#   - volume partagé en accès redirigé ou hors ligne → WARNING / CRITICAL ;
#     occupation ≥ -Warning / -Critical % (défaut 80 / 90)
#
# Paramètres :
#   -Exclure : Rôles à ignorer, expression régulière
#   -Warning : Occupation d'un volume partagé avant WARNING, en % (défaut 80)
#   -Critical : Occupation d'un volume partagé avant CRITICAL, en % (défaut 90)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_cluster_windows.ps1
#
#   Rôles d'essai ignorés :
#   .\check_cluster_windows.ps1 -Exclure '^Essai'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_cluster_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_cluster_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_cluster_windows
# =============================================================================

param(
    [string]$Exclure = '',
    [double]$Warning = 80,
    [double]$Critical = 90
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
$prefixe = 'Cluster Windows'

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

if (-not (Get-Module -ListAvailable -Name FailoverClusters)) { Stop-Inconnu 'module FailoverClusters absent de ce serveur' }
Import-Module FailoverClusters -WarningAction SilentlyContinue

try { $grappe = Get-Cluster } catch { Add-Probleme $ETAT_CRITICAL "service de cluster arrete ou injoignable sur $env:COMPUTERNAME"; Write-Conclusion '' }
$noeuds = @(Get-ClusterNode); $enLigne = 0
foreach ($n in $noeuds) {
    switch ("$($n.State)") { 'Up' { $enLigne++ } 'Paused' { $enLigne++; Add-Probleme $ETAT_WARNING "noeud $($n.Name) en pause" } default { Add-Probleme $ETAT_CRITICAL "noeud $($n.Name) $($n.State)" } }
}
$roles = @(Get-ClusterGroup | Where-Object { "$($_.GroupType)" -ne 'AvailableStorage' -and (-not $Exclure -or $_.Name -notmatch $Exclure) })
foreach ($g in $roles) {
    if ("$($g.State)" -in 'Online', 'Pending') { continue }
    if ("$($g.State)" -eq 'PartialOnline') { Add-Probleme $ETAT_WARNING "role $($g.Name) partiellement en ligne sur $($g.OwnerNode)"; continue }
    Add-Probleme $ETAT_CRITICAL "role $($g.Name) $($g.State) sur $($g.OwnerNode)"
}
$temoin = (Get-ClusterQuorum).QuorumResource; $libelle = 'sans temoin'
if ($temoin) { $libelle = "temoin $($temoin.Name)"; if ("$($temoin.State)" -ne 'Online') { Add-Probleme $ETAT_CRITICAL "temoin de quorum $($temoin.Name) $($temoin.State)" } }
elseif ($noeuds.Count % 2 -eq 0) { Add-Probleme $ETAT_WARNING "aucun temoin de quorum pour $($noeuds.Count) noeuds" }
foreach ($r in Get-ClusterNetwork) { if ("$($r.State)" -ne 'Up') { Add-Probleme $ETAT_WARNING "reseau $($r.Name) $($r.State)" } }
$volumes = @(Get-ClusterSharedVolume -ErrorAction SilentlyContinue)
foreach ($v in $volumes) {
    if ("$($v.State)" -ne 'Online') { Add-Probleme $ETAT_CRITICAL "volume $($v.Name) $($v.State)"; continue }
    foreach ($e in @($v | Get-ClusterSharedVolumeState)) { if ("$($e.StateInfo)" -ne 'Direct') { Add-Probleme $ETAT_WARNING "volume $($v.Name) en acces $($e.StateInfo) sur $($e.Node)" } }
    $part = [math]::Round($v.SharedVolumeInfo[0].Partition.PercentFree); $part = 100 - $part
    Compare-Seuil $part $Warning $Critical "volume $($v.Name) occupe a $part %"; Add-Mesure "occupation_$($v.Name)" $part '%' $Warning $Critical
}
Add-Mesure 'noeuds' $noeuds.Count
Add-Mesure 'noeuds_en_ligne' $enLigne
Add-Mesure 'roles' $roles.Count
Write-Conclusion "$($grappe.Name) : $enLigne noeud(s) en ligne sur $($noeuds.Count), $($roles.Count) role(s) en marche, $libelle, $($volumes.Count) volume(s) partage(s)"
