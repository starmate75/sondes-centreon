#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_exchange_bases.ps1
# Description : Contrôle les bases d'un serveur Exchange : base démontée, copie
#               de groupe de disponibilité (DAG) en échec ou en retard, et
#               sauvegarde trop ancienne
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_exchange_bases.ps1 [-Warning <n>] [-Critical <n>]
#               [-Copie <n>] [-Rejeu <n>] [-SansSauvegarde]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans sauvegarde complète, Exchange ne purge jamais ses journaux de
# transactions : le volume se remplit, puis la base se démonte d'un coup, et la
# messagerie avec. L'âge de la sauvegarde annonce la panne avec des jours
# d'avance.
#
# Droits : membre du groupe View-Only Organization Management
#
# Contrôles :
#   - base démontée → CRITICAL
#   - copie DAG ni Mounted ni Healthy → CRITICAL ; journaux en attente ≥ -Copie
#     / -Rejeu (défaut 10 / 100) → WARNING
#   - index de contenu en échec → WARNING
#   - dernière sauvegarde complète plus vieille que -Warning / -Critical heures
#     (défaut 26 / 74), sauf avec -SansSauvegarde
#
# Paramètres :
#   -Warning : Âge de la dernière sauvegarde complète avant WARNING, en heures
#       (défaut 26)
#   -Critical : Âge de la dernière sauvegarde complète avant CRITICAL, en
#       heures (défaut 74)
#   -Copie : Journaux en attente de copie avant WARNING (défaut 10)
#   -Rejeu : Journaux en attente de rejeu avant WARNING (défaut 100)
#   -SansSauvegarde : Ne pas juger l'âge des sauvegardes
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_exchange_bases.ps1
#
#   Copies protégées par le seul DAG :
#   .\check_exchange_bases.ps1 -SansSauvegarde
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_exchange_bases = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_exchange_bases.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_exchange_bases
# =============================================================================

param(
    [double]$Warning = 26,
    [double]$Critical = 74,
    [double]$Copie = 10,
    [double]$Rejeu = 100,
    [switch]$SansSauvegarde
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
$prefixe = 'Bases Exchange'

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

$ajout = 'Microsoft.Exchange.Management.PowerShell.SnapIn'
if (-not (Get-PSSnapin -Registered -Name $ajout -ErrorAction SilentlyContinue)) { Stop-Inconnu 'outils de gestion Exchange absents de ce serveur' }
Add-PSSnapin $ajout
$bases = @(Get-MailboxDatabase -Server $env:COMPUTERNAME -Status)
if ($bases.Count -eq 0) { Stop-Inconnu 'aucune base sur ce serveur' }
$montees = 0; $pire = 0
foreach ($b in $bases) {
    if ($b.Mounted) { $montees++ } else { Add-Probleme $ETAT_CRITICAL "base $($b.Name) demontee" }
    if ($SansSauvegarde) { continue }
    if (-not $b.LastFullBackup) { Add-Probleme $ETAT_CRITICAL "base $($b.Name) jamais sauvegardee"; continue }
    $heures = [math]::Round(((Get-Date) - $b.LastFullBackup).TotalHours, 1); if ($heures -gt $pire) { $pire = $heures }
    Compare-Seuil $heures $Warning $Critical "base $($b.Name) sauvegardee il y a $(Format-Duree ($heures * 3600))"
}
$copies = @(Get-MailboxDatabaseCopyStatus -Server $env:COMPUTERNAME)
foreach ($c in $copies) {
    if ("$($c.Status)" -notin 'Mounted', 'Healthy') { Add-Probleme $ETAT_CRITICAL "copie $($c.Name) $($c.Status)" }
    Compare-Seuil ([double]$c.CopyQueueLength) $Copie -1 "copie $($c.Name) : $($c.CopyQueueLength) journaux a copier"
    Compare-Seuil ([double]$c.ReplayQueueLength) $Rejeu -1 "copie $($c.Name) : $($c.ReplayQueueLength) journaux a rejouer"
    if ("$($c.ContentIndexState)" -match 'Failed|Suspended') { Add-Probleme $ETAT_WARNING "copie $($c.Name) : index $($c.ContentIndexState)" }
}
Add-Mesure 'bases' $bases.Count
Add-Mesure 'bases_montees' $montees
if (-not $SansSauvegarde) { Add-Mesure 'age_sauvegarde' ([math]::Round($pire * 3600)) 's' ($Warning * 3600) ($Critical * 3600) }
Write-Conclusion "$montees base(s) montee(s) sur $($bases.Count), $($copies.Count) copie(s) saine(s)$(if (-not $SansSauvegarde) { ", sauvegarde la plus ancienne : $(Format-Duree ($pire * 3600))" })"
