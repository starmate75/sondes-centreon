#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vss.ps1
# Description : Contrôle les clichés instantanés de Windows (VSS) : rédacteurs
#               en échec, âge du dernier cliché et place réservée
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_vss.ps1 [-Volumes <liste>] [-Warning <n>]
#               [-Critical <n>] [-Place <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Tous les logiciels de sauvegarde de Windows passent par VSS. Un seul
# rédacteur en échec, celui de SQL Server ou de l'annuaire, et la sauvegarde
# échoue ou, pire, réussit sans la base. Un redémarrage du service concerné
# suffit en général.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - rédacteur en échec → CRITICAL, avec son nom et son erreur
#   - volume de -Volumes sans cliché → CRITICAL ; dernier cliché plus vieux que
#     -Warning / -Critical heures (défaut 26 / 50)
#   - place réservée utilisée ≥ -Place % (défaut 90) → WARNING : les plus
#     anciens vont disparaître
#
# Paramètres :
#   -Volumes : Volumes qui doivent avoir des clichés, séparés par des virgules
#       (C:,D:)
#   -Warning : Âge du dernier cliché avant WARNING, en heures (défaut 26)
#   -Critical : Âge du dernier cliché avant CRITICAL, en heures (défaut 50)
#   -Place : Place réservée aux clichés utilisée avant WARNING, en % (défaut
#       90)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_vss.ps1
#
#   Serveur de fichiers, clichés deux fois par jour :
#   .\check_vss.ps1 -Volumes D:,E: -Warning 14 -Critical 30
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_vss = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_vss.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_vss
# =============================================================================

param(
    [string[]]$Volumes = @(),
    [double]$Warning = 26,
    [double]$Critical = 50,
    [double]$Place = 90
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
$prefixe = 'Cliches VSS'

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
$Volumes = @($Volumes | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

# La sortie de vssadmin est traduite, mais ses codes d'etat entre crochets ne le sont pas
$lignes = @(& "$env:SystemRoot\System32\vssadmin.exe" list writers 2>&1 | ForEach-Object { "$_" })
if ($LASTEXITCODE -ne 0) { Stop-Inconnu "vssadmin a echoue : $($lignes | Where-Object { $_.Trim() } | Select-Object -Last 1)" }
$redacteurs = 0; $nom = ''; $enEchec = $false
foreach ($l in $lignes) {
    if ($l -match "^\S.*:\s*'(.+)'\s*$") { $nom = $Matches[1]; $redacteurs++; $enEchec = $false }
    elseif ($l -match ':\s*\[(\d+)\]\s*(.*)$') { $enEchec = [int]$Matches[1] -ge 7; $libelle = $Matches[2].Trim(); if ($enEchec) { Add-Probleme $ETAT_CRITICAL "redacteur $nom en echec ($libelle)" } }
}
if ($redacteurs -eq 0) { Stop-Inconnu 'aucun redacteur VSS dans la reponse de vssadmin' }
$lettres = @{}; foreach ($v in Get-CimInstance -ClassName Win32_Volume) { $lettres[$v.DeviceID] = "$($v.Name)".TrimEnd('\') }
$dernier = @{}; $cliches = @(Get-CimInstance -ClassName Win32_ShadowCopy)
foreach ($c in $cliches) { $v = $lettres[$c.VolumeName]; if ($v -and (-not $dernier.ContainsKey($v) -or $c.InstallDate -gt $dernier[$v])) { $dernier[$v] = $c.InstallDate } }
foreach ($v in $Volumes) {
    $v = "$($v.TrimEnd(':', '\')):"
    if (-not $dernier.ContainsKey($v)) { Add-Probleme $ETAT_CRITICAL "$v sans aucun cliche"; continue }
    $heures = ((Get-Date) - $dernier[$v]).TotalHours
    Compare-Seuil $heures $Warning $Critical "$v : dernier cliche il y a $(Format-Duree ($heures * 3600))"
}
foreach ($s in Get-CimInstance -ClassName Win32_ShadowStorage) {
    if ($s.MaxSpace -le 0 -or $s.MaxSpace -ge [uint64]::MaxValue) { continue }
    $part = [math]::Round([double]$s.UsedSpace * 100 / [double]$s.MaxSpace)
    Compare-Seuil $part $Place -1 "place des cliches de $($lettres[$s.Volume.DeviceID]) utilisee a $part %"
}
Add-Mesure 'redacteurs' $redacteurs
Add-Mesure 'cliches' $cliches.Count
Write-Conclusion "$redacteurs redacteur(s) VSS sains, $($cliches.Count) cliche(s) present(s)"
