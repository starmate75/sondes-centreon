#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hyperv_machines.ps1
# Description : Surveille les machines virtuelles d'un hôte Hyper-V : arrêtées
#               à tort, en pause, sans battement de cœur, et mémoire dynamique
#               à bout
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_hyperv_machines.ps1 [-Attendues <liste>]
#               [-Exclure <texte>] [-Pression <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le volume qui porte les disques se remplit, Hyper-V met les machines en
# pause : elles existent, elles ne sont pas arrêtées, et plus rien ne répond.
# Le battement de cœur, lui, vient de l'intérieur : sans lui, le système invité
# est figé ou n'a pas démarré.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - machine attendue arrêtée → CRITICAL ; en pause critique → CRITICAL, en
#     pause → WARNING
#   - battement de cœur perdu → CRITICAL ; sans contact (services d'intégration
#     absents) : compté
#   - mémoire dynamique demandée ≥ -Pression % de l'attribuée (défaut 100) →
#     WARNING
#
# Paramètres :
#   -Attendues : Machines qui doivent tourner, séparées par des virgules
#       (défaut : celles qui démarrent avec l'hôte)
#   -Exclure : Machines à ignorer, expression régulière
#   -Pression : Mémoire demandée avant WARNING, en % de la mémoire attribuée
#       (défaut 100)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_hyperv_machines.ps1
#
#   Deux machines vitales :
#   .\check_hyperv_machines.ps1 -Attendues DC01,SQL01
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_hyperv_machines = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_hyperv_machines.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_hyperv_machines
# =============================================================================

param(
    [string[]]$Attendues = @(),
    [string]$Exclure = '',
    [double]$Pression = 100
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
$prefixe = 'Machines Hyper-V'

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

# Lancé par -File, PowerShell reçoit la liste en une seule chaîne
$Attendues = @($Attendues | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

if (-not (Get-Module -ListAvailable -Name Hyper-V)) { Stop-Inconnu 'module Hyper-V absent de ce serveur' }
Import-Module Hyper-V -WarningAction SilentlyContinue

$machines = @(Get-VM | Where-Object { -not $Exclure -or $_.Name -notmatch $Exclure })
foreach ($a in $Attendues) { if (@($machines | Where-Object { $_.Name -eq $a }).Count -eq 0) { Add-Probleme $ETAT_CRITICAL "machine $a absente de cet hote" } }
$actives = 0; $muettes = 0
foreach ($m in $machines) {
    $situation = "$($m.State)"
    $attendue = $Attendues -contains $m.Name -or ($Attendues.Count -eq 0 -and "$($m.AutomaticStartAction)" -eq 'Start')
    if ($situation -match 'Critical$') { Add-Probleme $ETAT_CRITICAL "$($m.Name) en etat critique ($situation), stockage plein ou perdu"; continue }
    if ($situation -eq 'Paused') { Add-Probleme $ETAT_WARNING "$($m.Name) en pause"; continue }
    if ($situation -ne 'Running') { if ($attendue) { Add-Probleme $ETAT_CRITICAL "$($m.Name) $(if ($situation -eq 'Off') { 'arretee' } elseif ($situation -eq 'Saved') { 'en etat enregistre' } else { $situation })" }; continue }
    $actives++; $coeur = "$($m.Heartbeat)"
    if ($coeur -match 'LostCommunication|Error') { Add-Probleme $ETAT_CRITICAL "$($m.Name) : battement de coeur perdu, systeme fige" }
    elseif ($coeur -match 'NoContact|Disabled' -or -not $coeur) { $muettes++ }
    if ($m.DynamicMemoryEnabled -and $m.MemoryAssigned -gt 0 -and $m.MemoryDemand -gt 0) {
        $p = [math]::Round($m.MemoryDemand * 100 / $m.MemoryAssigned)
        if ($m.MemoryAssigned -ge $m.MemoryMaximum * 0.98) { Compare-Seuil $p $Pression -1 "$($m.Name) : memoire dynamique au maximum, demande a $p %" }
    }
}
Add-Mesure 'machines' $machines.Count
Add-Mesure 'machines_actives' $actives
Add-Mesure 'machines_sans_contact' $muettes
Write-Conclusion "$actives machine(s) en marche sur $($machines.Count)$(if ($muettes) { ", dont $muettes sans battement de coeur" })"
