#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bitlocker.ps1
# Description : Vérifie que les volumes d'une machine Windows sont chiffrés par
#               BitLocker, que la protection n'est pas suspendue et qu'une clé
#               de récupération existe
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_bitlocker.ps1 [-Volumes <liste>] [-Tous]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une mise à jour de micrologiciel suspend BitLocker pour un redémarrage, et
# parfois pour toujours : le disque reste chiffré, mais la clé est écrite en
# clair à côté. L'interface dit toujours « BitLocker activé ».
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - volume exigé non chiffré → CRITICAL
#   - protection suspendue → CRITICAL : la clé est lisible sur le disque
#   - chiffrement en cours ou interrompu → WARNING, avec l'avancement
#   - aucun mot de passe de récupération → WARNING : disque perdu si le TPM
#     change
#
# Paramètres :
#   -Volumes : Lettres des volumes exigés, séparées par des virgules (défaut :
#       volume système)
#   -Tous : Exiger tous les volumes fixes
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_bitlocker.ps1
#
#   Portable avec un volume de données :
#   .\check_bitlocker.ps1 -Volumes C:,D:
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_bitlocker = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_bitlocker.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_bitlocker
# =============================================================================

param(
    [string[]]$Volumes = @(),
    [switch]$Tous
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
$prefixe = 'BitLocker'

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

# Lancé par -File, PowerShell reçoit la liste en une seule chaîne
$Volumes = @($Volumes | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

if (-not (Get-Module -ListAvailable -Name BitLocker)) { Stop-Inconnu 'module BitLocker absent de ce serveur' }
Import-Module BitLocker -WarningAction SilentlyContinue

$cibles = @($Volumes | ForEach-Object { "$($_.TrimEnd(':', '\')):" })
$tousVolumes = @(Get-BitLockerVolume)
if ($Tous) { $fixes = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' | ForEach-Object { $_.DeviceID }); $cibles = $fixes }
elseif ($cibles.Count -eq 0) { $cibles = @($env:SystemDrive) }
$proteges = 0; $detail = @()
foreach ($c in $cibles) {
    $v = $tousVolumes | Where-Object { $_.MountPoint -eq $c } | Select-Object -First 1
    if (-not $v) { Add-Probleme $ETAT_CRITICAL "$c absent, ou non chiffrable (partition de demarrage non separee)"; continue }
    $situation = "$($v.VolumeStatus)"
    if ($situation -eq 'FullyDecrypted') { Add-Probleme $ETAT_CRITICAL "$c non chiffre"; continue }
    if ($situation -ne 'FullyEncrypted') { Add-Probleme $ETAT_WARNING "$c : $situation a $($v.EncryptionPercentage) %" }
    if ("$($v.ProtectionStatus)" -ne 'On' -and $situation -eq 'FullyEncrypted') { Add-Probleme $ETAT_CRITICAL "$c : protection suspendue, cle lisible sur le disque" }
    $genres = @($v.KeyProtector | ForEach-Object { "$($_.KeyProtectorType)" })
    if ($genres -notcontains 'RecoveryPassword') { Add-Probleme $ETAT_WARNING "$c : aucun mot de passe de recuperation" }
    $proteges++; $detail += "$c $($v.EncryptionMethod) ($($genres -join ', '))"
}
Add-Mesure 'volumes' $cibles.Count
Add-Mesure 'volumes_chiffres' $proteges
Write-Conclusion "$proteges volume(s) chiffre(s) et proteges : $($detail -join ' ; ')"
