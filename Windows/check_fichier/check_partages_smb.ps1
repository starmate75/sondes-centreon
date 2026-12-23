#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_partages_smb.ps1
# Description : Contrôle les partages d'un serveur de fichiers Windows :
#               partage disparu, ouvert à tout le monde, ou serveur saturé de
#               fichiers ouverts
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_partages_smb.ps1 [-Attendus <liste>] [-Exclure <texte>]
#               [-Fichiers <n>] [-SansDroits]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un partage disparaît quand son disque n'est pas monté au démarrage : le
# service Serveur, lui, tourne. Et « Tout le monde, contrôle total » sur le
# partage reporte toute la sécurité sur les droits NTFS, que quelqu'un finira
# par casser.
#
# Contrôles :
#   - service Serveur arrêté, ou partage de -Attendus absent → CRITICAL
#   - dossier d'un partage inexistant → CRITICAL
#   - partage donnant le contrôle total ou la modification à Tout le monde →
#     WARNING
#   - fichiers ouverts ≥ -Fichiers (défaut : aucun) → WARNING
#
# Paramètres :
#   -Attendus : Partages exigés, séparés par des virgules
#   -Exclure : Partages à ignorer pour les droits, expression régulière
#   -Fichiers : Fichiers ouverts avant WARNING (défaut : aucun)
#   -SansDroits : Ne pas examiner les droits de partage
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_partages_smb.ps1
#
#   Trois partages essentiels :
#   .\check_partages_smb.ps1 -Attendus Commun,Compta,Profils$
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_partages_smb = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_partages_smb.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_partages_smb
# =============================================================================

param(
    [string[]]$Attendus = @(),
    [string]$Exclure = '^(NETLOGON|SYSVOL|print\$)$',
    [double]$Fichiers = -1,
    [switch]$SansDroits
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
$prefixe = 'Partages SMB'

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
$Attendus = @($Attendus | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if ((Get-Service -Name LanmanServer).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service Serveur (LanmanServer) arrete'; Write-Conclusion '' }
$partages = @(Get-SmbShare | Where-Object { -not $_.Special -and "$($_.ShareType)" -eq 'FileSystemDirectory' })
$noms = @(Get-SmbShare | ForEach-Object { $_.Name })
foreach ($a in $Attendus) { if ($noms -notcontains $a) { Add-Probleme $ETAT_CRITICAL "partage $a absent" } }
foreach ($p in $partages) {
    if (-not (Test-Path -LiteralPath $p.Path)) { Add-Probleme $ETAT_CRITICAL "partage $($p.Name) : dossier $($p.Path) introuvable" }
    if ($SansDroits -or ($Exclure -and $p.Name -match $Exclure)) { continue }
    foreach ($d in Get-SmbShareAccess -Name $p.Name -ErrorAction SilentlyContinue) {
        if ("$($d.AccessControlType)" -ne 'Allow' -or "$($d.AccessRight)" -notin 'Full', 'Change') { continue }
        # Le nom du groupe est traduit, son identifiant S-1-1-0 non
        $sid = try { (New-Object Security.Principal.NTAccount($d.AccountName)).Translate([Security.Principal.SecurityIdentifier]).Value } catch { '' }
        if ($sid -eq 'S-1-1-0') { Add-Probleme $ETAT_WARNING "partage $($p.Name) : $($d.AccountName) en $(if ("$($d.AccessRight)" -eq 'Full') { 'controle total' } else { 'modification' })" }
    }
}
$sessions = @(Get-SmbSession -ErrorAction SilentlyContinue).Count; $ouverts = @(Get-SmbOpenFile -ErrorAction SilentlyContinue).Count
Compare-Seuil $ouverts $Fichiers -1 "$ouverts fichiers ouverts"
Add-Mesure 'partages' $partages.Count
Add-Mesure 'sessions' $sessions
Add-Mesure 'fichiers_ouverts' $ouverts '' $Fichiers
Write-Conclusion "$($partages.Count) partage(s), $sessions session(s), $ouverts fichier(s) ouvert(s)"
