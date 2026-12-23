#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ad_privileges.ps1
# Description : Vérifie que les groupes à privilèges d'Active Directory ne
#               contiennent que les comptes attendus, groupes imbriqués compris
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_ad_privileges.ps1 [-Attendus <liste>] [-Maximum <n>]
#               [-AjoutsRecents <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un compte ajouté aux administrateurs du domaine un vendredi soir est l'étape
# qui précède le rançongiciel. C'est aussi, plus souvent, un oubli de projet.
# Dans les deux cas, il faut le savoir le jour même.
#
# Les groupes sont désignés par leur identifiant, indépendant de la langue :
# administrateurs du domaine, de l'entreprise et du schéma, opérateurs de
# compte, de serveur, de sauvegarde et d'impression.
#
# Droits : lecture de l'annuaire, donc tout compte du domaine
#
# Contrôles :
#   - compte membre d'un groupe à privilèges et absent de -Attendus → CRITICAL,
#     avec le groupe ; le compte Administrateur intégré est toujours admis
#   - ajout de moins de -AjoutsRecents heures → WARNING, si demandé
#   - comptes à privilèges ≥ -Maximum → WARNING, si demandé
#
# Paramètres :
#   -Attendus : Comptes admis en plus du compte intégré (Administrateur),
#       séparés par des virgules ; caractères génériques acceptés
#   -Maximum : Nombre de comptes à privilèges avant WARNING (défaut : aucun)
#   -AjoutsRecents : Signaler tout ajout fait depuis moins de ce nombre
#       d'heures, même attendu (défaut 0 : non)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_ad_privileges.ps1
#
#   Comptes d'administration nommés, ajouts signalés un jour :
#   .\check_ad_privileges.ps1 -Attendus 'adm-*' -AjoutsRecents 24
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_ad_privileges = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_ad_privileges.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_ad_privileges
# =============================================================================

param(
    [string[]]$Attendus = @(),
    [double]$Maximum = -1,
    [double]$AjoutsRecents = 0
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
$prefixe = 'Privileges AD'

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

if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) { Stop-Inconnu 'module ActiveDirectory absent de ce serveur' }
Import-Module ActiveDirectory -WarningAction SilentlyContinue

$domaine = Get-ADDomain; $racine = Get-ADDomain -Identity (Get-ADForest).RootDomain
$groupes = @("$($domaine.DomainSID)-512", "$($racine.DomainSID)-518", "$($racine.DomainSID)-519", 'S-1-5-32-544', 'S-1-5-32-548', 'S-1-5-32-549', 'S-1-5-32-550', 'S-1-5-32-551')
$comptes = @{}; $lus = 0; $recents = @(); $integres = @()
foreach ($sid in $groupes) {
    $serveur = $domaine.DNSRoot; if ($sid -match '-51[89]$') { $serveur = $racine.DNSRoot }
    $g = Get-ADGroup -Identity $sid -Server $serveur; $lus++
    foreach ($m in Get-ADGroupMember -Identity $sid -Server $serveur -Recursive) {
        if ("$($m.SID)" -like '*-500') { $integres += $m.SamAccountName }
        if (-not $comptes.ContainsKey($m.SamAccountName)) { $comptes[$m.SamAccountName] = @() }
        $comptes[$m.SamAccountName] += $g.Name
    }
    if ($AjoutsRecents -le 0) { continue }
    # Les metadonnees de replication datent chaque ajout, sans avoir a garder de releve
    foreach ($r in Get-ADReplicationAttributeMetadata -Object $g.DistinguishedName -Server $domaine.PDCEmulator -ShowAllLinkedValues -Properties member -ErrorAction SilentlyContinue) {
        $vide = "$($r.LastOriginatingDeleteTime)" -and $r.LastOriginatingDeleteTime.Year -gt 1601
        if (-not $vide -and $r.AttributeValue -and $r.LastOriginatingChangeTime -gt (Get-Date).AddHours(-$AjoutsRecents)) { $recents += "$(($r.AttributeValue -split ',')[0] -replace '^CN=', '') dans $($g.Name)" }
    }
}
foreach ($c in $comptes.Keys | Sort-Object) {
    # Le compte integre change de nom avec la langue, pas d'identifiant
    $admis = $integres -contains $c
    foreach ($a in $Attendus) { if ($c -like $a) { $admis = $true } }
    if (-not $admis) { Add-Probleme $ETAT_CRITICAL "$c inattendu dans $(($comptes[$c] | Sort-Object -Unique) -join ', ')" }
}
if ($recents.Count -gt 0) { Add-Probleme $ETAT_WARNING "ajout(s) depuis moins de $AjoutsRecents h : $(($recents | Sort-Object -Unique) -join ', ')" }
Compare-Seuil $comptes.Count $Maximum -1 "$($comptes.Count) comptes a privileges"
Add-Mesure 'comptes_a_privileges' $comptes.Count '' $Maximum
Write-Conclusion "$($comptes.Count) compte(s) a privileges dans $lus groupe(s), tous attendus"
