#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hyperv_replica.ps1
# Description : Contrôle la réplication Hyper-V (Hyper-V Replica) : machines en
#               erreur, retard de la copie et réplications suspendues
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_hyperv_replica.ps1 [-Warning <n>] [-Critical <n>]
#               [-Attendues <liste>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Après trop d'échecs, Hyper-V suspend la réplication d'une machine et attend
# qu'on la relance à la main. La machine tourne, la copie de l'autre site
# vieillit, et le plan de reprise n'existe plus que sur le papier.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - santé critique, ou réplication en erreur → CRITICAL ; avertissement ou
#     réplication suspendue → WARNING
#   - dernière copie plus vieille que -Warning / -Critical heures (défaut 1 /
#     24)
#   - machine de -Attendues non répliquée → CRITICAL ; aucune réplication : OK,
#     signalé
#
# Paramètres :
#   -Warning : Âge de la dernière copie avant WARNING, en heures (défaut 1)
#   -Critical : Âge de la dernière copie avant CRITICAL, en heures (défaut 24)
#   -Attendues : Machines qui doivent être répliquées, séparées par des
#       virgules
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_hyperv_replica.ps1
#
#   Copie toutes les 15 minutes :
#   .\check_hyperv_replica.ps1 -Warning 0.75 -Critical 4 -Attendues SQL01
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_hyperv_replica = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_hyperv_replica.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_hyperv_replica
# =============================================================================

param(
    [double]$Warning = 1,
    [double]$Critical = 24,
    [string[]]$Attendues = @()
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
$prefixe = 'Replication Hyper-V'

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

# Lancé par -File, PowerShell reçoit la liste en une seule chaîne
$Attendues = @($Attendues | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

if (-not (Get-Module -ListAvailable -Name Hyper-V)) { Stop-Inconnu 'module Hyper-V absent de ce serveur' }
Import-Module Hyper-V -WarningAction SilentlyContinue

$copies = @(Get-VMReplication); $pire = 0
foreach ($a in $Attendues) { if (@($copies | Where-Object { $_.VMName -eq $a }).Count -eq 0) { Add-Probleme $ETAT_CRITICAL "$a non repliquee" } }
foreach ($c in $copies) {
    $situation = "$($c.State)"; $sante = "$($c.Health)"
    if ($sante -eq 'Critical' -or $situation -match 'Error|Critical|ResynchronizeRequired|WaitingForStartResynchronize') { Add-Probleme $ETAT_CRITICAL "$($c.VMName) : replication $situation vers $($c.ReplicaServer)" }
    elseif ($sante -eq 'Warning' -or $situation -match 'Suspended|Paused') { Add-Probleme $ETAT_WARNING "$($c.VMName) : replication $situation vers $($c.ReplicaServer), sante $sante" }
    if ($c.LastReplicationTime) {
        $heures = [math]::Round(((Get-Date) - $c.LastReplicationTime).TotalHours, 2); if ($heures -gt $pire) { $pire = $heures }
        Compare-Seuil $heures $Warning $Critical "$($c.VMName) : derniere copie il y a $(Format-Duree ($heures * 3600))"
    } elseif ($situation -notmatch 'Initial') { Add-Probleme $ETAT_CRITICAL "$($c.VMName) : jamais repliquee" }
}
Add-Mesure 'replications' $copies.Count
Add-Mesure 'age_maximal' ([math]::Round($pire * 3600)) 's' ($Warning * 3600) ($Critical * 3600)
if ($copies.Count -eq 0) { Write-Conclusion 'aucune replication configuree' }
Write-Conclusion "$($copies.Count) machine(s) repliquee(s), la plus ancienne copie date de $(Format-Duree ($pire * 3600))"
