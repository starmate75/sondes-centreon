#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hyperv_hote.ps1
# Description : Contrôle un hôte Hyper-V : points de contrôle oubliés, disques
#               dynamiques promis au-delà de la place réelle, et disques
#               différentiels orphelins
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_hyperv_hote.ps1 [-Warning <n>] [-Critical <n>]
#               [-Promis <n>] [-Exclure <texte>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un point de contrôle n'est pas une sauvegarde : c'est un disque différentiel
# qui grossit à chaque écriture. Une sauvegarde interrompue en laisse un, caché
# de la console, et un matin le volume est plein et toutes les machines sont en
# pause.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - point de contrôle plus vieux que -Warning / -Critical jours (défaut 7 /
#     60)
#   - disque différentiel attaché sans point de contrôle → WARNING : reste
#     d'une sauvegarde interrompue
#   - taille maximale des disques d'un volume ≥ -Promis % de sa capacité
#     (défaut 100) → WARNING
#   - fichier de disque introuvable → CRITICAL
#
# Paramètres :
#   -Warning : Âge d'un point de contrôle avant WARNING, en jours (défaut 7)
#   -Critical : Âge d'un point de contrôle avant CRITICAL, en jours (défaut 60)
#   -Promis : Taille maximale des disques d'un volume avant WARNING, en % de sa
#       capacité (défaut 100)
#   -Exclure : Machines à ignorer, expression régulière
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_hyperv_hote.ps1
#
#   Hôte d'essai :
#   .\check_hyperv_hote.ps1 -Warning 30 -Critical 180 -Promis 300
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_hyperv_hote = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_hyperv_hote.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_hyperv_hote
# =============================================================================

param(
    [double]$Warning = 7,
    [double]$Critical = 60,
    [double]$Promis = 100,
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
$prefixe = 'Hote Hyper-V'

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

# Met une taille en octets sous forme lisible
function Format-Taille {
    param([double]$Octets)
    $unites = 'o', 'Ko', 'Mo', 'Go', 'To', 'Po'; $i = 0
    while ($Octets -ge 1024 -and $i -lt 5) { $Octets /= 1024; $i++ }
    if ($i -eq 0) { return "$Octets o" }
    return ('{0:N1} {1}' -f $Octets, $unites[$i]) -replace ',', ''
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

if (-not (Get-Module -ListAvailable -Name Hyper-V)) { Stop-Inconnu 'module Hyper-V absent de ce serveur' }
Import-Module Hyper-V -WarningAction SilentlyContinue

$machines = @(Get-VM | Where-Object { -not $Exclure -or $_.Name -notmatch $Exclure })
$points = 0; $sommes = @{}; $disques = 0
foreach ($m in $machines) {
    $liste = @(Get-VMSnapshot -VM $m | Where-Object { "$($_.SnapshotType)" -notmatch 'Replica' }); $points += $liste.Count
    foreach ($s in $liste) {
        $age = [math]::Floor(((Get-Date) - $s.CreationTime).TotalDays)
        Compare-Seuil $age $Warning $Critical "$($m.Name) : point de controle '$($s.Name)' vieux de $age j"
    }
    foreach ($d in Get-VMHardDiskDrive -VM $m) {
        if (-not $d.Path -or $d.Path -match '^Disk ') { continue }
        $disques++
        try { $v = Get-VHD -Path $d.Path } catch { Add-Probleme $ETAT_CRITICAL "$($m.Name) : disque $(Split-Path -Leaf $d.Path) introuvable ou illisible"; continue }
        if ($liste.Count -eq 0 -and "$($v.VhdType)" -eq 'Differencing' -and $d.Path -like '*.avhd*') { Add-Probleme $ETAT_WARNING "$($m.Name) : $(Split-Path -Leaf $d.Path) sans point de controle, fusion non faite" }
        $lettre = (Split-Path -Qualifier $d.Path -ErrorAction SilentlyContinue)
        if ($lettre) { if (-not $sommes.ContainsKey($lettre)) { $sommes[$lettre] = [double]0 }; $sommes[$lettre] += [double]$v.Size }
    }
}
foreach ($l in $sommes.Keys) {
    $volume = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID = '$l'"
    if (-not $volume -or $volume.Size -le 0) { continue }
    $part = [math]::Round($sommes[$l] * 100 / $volume.Size)
    Compare-Seuil $part $Promis -1 "volume $l : $(Format-Taille $sommes[$l]) promis aux disques pour $(Format-Taille $volume.Size)"
    Add-Mesure "promis_$l" $part '%' $Promis
}
Add-Mesure 'points_de_controle' $points
Add-Mesure 'disques' $disques
Write-Conclusion "$($machines.Count) machine(s), $points point(s) de controle, $disques disque(s) virtuel(s)"
