#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ad_gpo.ps1
# Description : Compare chaque stratégie de groupe entre l'annuaire et le
#               SYSVOL : version différente, dossier absent ou orphelin,
#               stratégie liée nulle part
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_ad_gpo.ps1 [-NonLiees] [-Exclure <texte>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une stratégie vit à deux endroits : dans l'annuaire et dans le partage
# SYSVOL. Quand ils ne sont plus d'accord, les postes appliquent l'ancienne
# version, ou aucune, selon le contrôleur qui leur répond, et gpupdate annonce
# que tout va bien.
#
# Droits : lecture de l'annuaire et de SYSVOL, donc tout compte du domaine
#
# Contrôles :
#   - dossier d'une stratégie absent de SYSVOL, ou sans gpt.ini → CRITICAL
#   - versions différentes entre l'annuaire et SYSVOL → WARNING
#   - dossier orphelin dans SYSVOL → WARNING
#   - avec -NonLiees, stratégie liée nulle part → WARNING
#
# Paramètres :
#   -NonLiees : Signaler aussi les stratégies qui ne sont liées nulle part
#   -Exclure : Stratégies à ignorer, expression régulière sur le nom
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_ad_gpo.ps1
#
#   Ménage compris :
#   .\check_ad_gpo.ps1 -NonLiees -Exclure '^(Essai|Modele)'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_ad_gpo = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_ad_gpo.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_ad_gpo
# =============================================================================

param(
    [switch]$NonLiees,
    [string]$Exclure = ''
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
$prefixe = 'Strategies de groupe'

# Une erreur imprévue ne doit jamais passer pour un état sain
trap { Stop-Inconnu $_.Exception.Message }

# Retient un problème et élève l'état ; un CRITICAL passe avant un UNKNOWN
function Add-Probleme {
    param([int]$Niveau, [string]$Texte)
    $rang = @{ 0 = 0; 1 = 1; 3 = 2; 2 = 3 }
    if ($rang[$Niveau] -gt $rang[$script:etat]) { $script:etat = $Niveau }
    $script:problemes += New-Object PSObject -Property @{ Rang = $rang[$Niveau]; Texte = $Texte }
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

if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) { Stop-Inconnu 'module ActiveDirectory absent de ce serveur' }
Import-Module ActiveDirectory -WarningAction SilentlyContinue

if (-not (Get-Module -ListAvailable -Name GroupPolicy)) { Stop-Inconnu 'module GroupPolicy absent de ce serveur' }
Import-Module GroupPolicy -WarningAction SilentlyContinue

$domaine = Get-ADDomain
# Par le nom de la machine sur un controleur : le nom du domaine peut mener a un autre
$serveur = $domaine.DNSRoot; if ((Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole -ge 4) { $serveur = "$env:COMPUTERNAME.$($domaine.DNSRoot)" }
$dossier = "\\$serveur\SYSVOL\$($domaine.DNSRoot)\Policies"
if (-not (Test-Path -LiteralPath $dossier)) { Add-Probleme $ETAT_CRITICAL "SYSVOL injoignable ($dossier)"; Write-Conclusion '' }
$gpos = @(Get-ADObject -Server $serveur -SearchBase "CN=Policies,CN=System,$($domaine.DistinguishedName)" -LDAPFilter '(objectClass=groupPolicyContainer)' -Properties displayName, versionNumber)
$liens = ''
if ($NonLiees) {
    $liens = @(Get-ADObject -Server $serveur -LDAPFilter '(gPLink=*)' -Properties gPLink | ForEach-Object { $_.gPLink }) -join ''
    $sites = "CN=Sites,$((Get-ADRootDSE -Server $serveur).configurationNamingContext)"
    $liens += @(Get-ADObject -Server $serveur -SearchBase $sites -LDAPFilter '(gPLink=*)' -Properties gPLink | ForEach-Object { $_.gPLink }) -join ''
}
$connus = @()
foreach ($g in $gpos) {
    $connus += $g.Name; $nom = $g.displayName
    if ($Exclure -and $nom -match $Exclure) { continue }
    $fichier = "$dossier\$($g.Name)\gpt.ini"
    if (-not (Test-Path -LiteralPath $fichier)) { Add-Probleme $ETAT_CRITICAL "$nom : absente de SYSVOL"; continue }
    $version = -1
    foreach ($l in Get-Content -LiteralPath $fichier) { if ($l -match '^\s*Version\s*=\s*(\d+)') { $version = [int64]$Matches[1] } }
    if ($version -ne [int64]$g.versionNumber) { Add-Probleme $ETAT_WARNING "$nom : version $($g.versionNumber) dans l annuaire, $version dans SYSVOL" }
    if ($NonLiees -and $liens -notmatch [regex]::Escape($g.Name)) { Add-Probleme $ETAT_WARNING "$nom : liee nulle part" }
}
$orphelins = @(Get-ChildItem -LiteralPath $dossier -Directory | Where-Object { $_.Name -match '^\{' -and $connus -notcontains $_.Name } | ForEach-Object { $_.Name })
if ($orphelins.Count -gt 0) { Add-Probleme $ETAT_WARNING "$($orphelins.Count) dossier(s) orphelin(s) dans SYSVOL, dont $($orphelins[0])" }
Add-Mesure 'strategies' $gpos.Count
Add-Mesure 'dossiers_orphelins' $orphelins.Count
Write-Conclusion "$($gpos.Count) strategie(s), identiques dans l annuaire et SYSVOL"
