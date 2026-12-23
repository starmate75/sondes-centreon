#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dhcp_windows.ps1
# Description : Contrôle un serveur DHCP Windows : étendues saturées, serveur
#               non autorisé dans le domaine et basculement rompu
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_dhcp_windows.ps1 [-Warning <n>] [-Critical <n>]
#               [-Exclure <texte>] [-Basculement]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une étendue pleine ne prévient pas : les postes déjà là gardent leur adresse,
# les nouveaux n'en ont pas, et le premier appel vient de la salle de réunion.
# Un serveur retiré de la liste des serveurs autorisés cesse, lui, de répondre
# à tout le monde d'un coup.
#
# Droits : administrateur du serveur DHCP
#
# Contrôles :
#   - service arrêté, ou serveur non autorisé dans l'annuaire → CRITICAL
#   - étendue active occupée ≥ -Warning / -Critical % (défaut 85 / 95)
#   - adresses déclarées mauvaises (BAD_ADDRESS) → WARNING : conflit avec une
#     machine configurée à la main
#   - relation de basculement hors de l'état normal → WARNING ; avec
#     -Basculement, étendue sans basculement → WARNING
#
# Paramètres :
#   -Warning : Occupation d'une étendue avant WARNING, en % (défaut 85)
#   -Critical : Occupation d'une étendue avant CRITICAL, en % (défaut 95)
#   -Exclure : Étendues à ignorer, expression régulière sur l'adresse ou le nom
#   -Basculement : Exiger que toutes les étendues actives soient en basculement
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_dhcp_windows.ps1
#
#   Étendues du Wi-Fi invité ignorées :
#   .\check_dhcp_windows.ps1 -Exclure '^Invites'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_dhcp_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_dhcp_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_dhcp_windows
# =============================================================================

param(
    [double]$Warning = 85,
    [double]$Critical = 95,
    [string]$Exclure = '',
    [switch]$Basculement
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
$prefixe = 'DHCP Windows'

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

if (-not (Get-Module -ListAvailable -Name DhcpServer)) { Stop-Inconnu 'module DhcpServer absent de ce serveur' }
Import-Module DhcpServer -WarningAction SilentlyContinue

if ((Get-Service -Name DHCPServer).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service DHCP arrete'; Write-Conclusion '' }
if ((Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain) {
    $reglage = Get-DhcpServerSetting
    if (-not $reglage.IsAuthorized) { Add-Probleme $ETAT_CRITICAL 'serveur non autorise dans l annuaire, il ne repond a personne' }
}
$etendues = @(Get-DhcpServerv4Scope | Where-Object { "$($_.State)" -eq 'Active' -and (-not $Exclure -or ("$($_.ScopeId)" -notmatch $Exclure -and $_.Name -notmatch $Exclure)) })
$pire = 0; $pireNom = ''
foreach ($e in $etendues) {
    $s = Get-DhcpServerv4ScopeStatistics -ScopeId $e.ScopeId
    $part = [math]::Round([double]$s.PercentageInUse, 1); $nom = "$($e.ScopeId) $($e.Name)".Trim()
    if (-not $pireNom -or $part -gt $pire) { $pire = $part; $pireNom = $nom }
    Compare-Seuil $part $Warning $Critical "etendue $nom occupee a $part %, $($s.Free) adresse(s) libre(s)"
    $mauvaises = @(Get-DhcpServerv4Lease -ScopeId $e.ScopeId -BadLeases -ErrorAction SilentlyContinue).Count
    if ($mauvaises -gt 0) { Add-Probleme $ETAT_WARNING "etendue $nom : $mauvaises adresse(s) en conflit (BAD_ADDRESS)" }
    Add-Mesure "occupation_$($e.ScopeId)" $part '%' $Warning $Critical
}
$relations = @(Get-DhcpServerv4Failover -ErrorAction SilentlyContinue)
foreach ($r in $relations) { if ("$($r.State)" -ne 'Normal') { Add-Probleme $ETAT_WARNING "basculement $($r.Name) avec $($r.PartnerServer) en etat $($r.State)" } }
if ($Basculement) {
    $couvertes = @($relations | ForEach-Object { $_.ScopeId } | ForEach-Object { "$_" })
    foreach ($e in $etendues) { if ($couvertes -notcontains "$($e.ScopeId)") { Add-Probleme $ETAT_WARNING "etendue $($e.ScopeId) sans basculement" } }
}
Add-Mesure 'etendues' $etendues.Count
if ($etendues.Count -eq 0) { Write-Conclusion 'service en marche, aucune etendue active' }
Write-Conclusion "$($etendues.Count) etendue(s), la plus remplie a $pire % ($pireNom)$(if ($relations.Count) { ", $($relations.Count) relation(s) de basculement" })"
