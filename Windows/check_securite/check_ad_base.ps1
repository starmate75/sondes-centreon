#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ad_base.ps1
# Description : Contrôle ce qui rend un annuaire Active Directory récupérable :
#               âge de la dernière sauvegarde, corbeille, réserve
#               d'identifiants (RID) et place de la base NTDS
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_ad_base.ps1 [-Warning <n>] [-Critical <n>] [-Rid <n>]
#               [-Espace <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une sauvegarde d'annuaire plus vieille que la durée de vie des objets
# supprimés (180 jours) ne sert plus à rien : la restaurer ferait revenir des
# comptes effacés, et Windows la refuse. Active Directory note lui-même la date
# de sa dernière sauvegarde, quel que soit le logiciel qui l'a faite.
#
# Droits : administrateur du contrôleur de domaine
#
# Contrôles :
#   - dernière sauvegarde de l'annuaire plus vieille que -Warning / -Critical
#     jours (défaut 8 / 60), ou jamais faite → CRITICAL
#   - corbeille Active Directory désactivée → WARNING : un compte effacé ne
#     revient pas
#   - identifiants RID consommés ≥ -Rid % (défaut 80) → WARNING
#   - espace libre du volume de NTDS.dit < -Espace Go (défaut 5) → CRITICAL
#
# Paramètres :
#   -Warning : Âge de la dernière sauvegarde de l'annuaire avant WARNING, en
#       jours (défaut 8)
#   -Critical : Âge de la dernière sauvegarde de l'annuaire avant CRITICAL, en
#       jours (défaut 60)
#   -Rid : Identifiants RID consommés avant WARNING, en % (défaut 80)
#   -Espace : Espace libre du volume de la base avant CRITICAL, en Go (défaut
#       5)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_ad_base.ps1
#
#   Annuaire sauvegardé chaque nuit :
#   .\check_ad_base.ps1 -Warning 2 -Critical 7
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_ad_base = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_ad_base.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_ad_base
# =============================================================================

param(
    [double]$Warning = 8,
    [double]$Critical = 60,
    [double]$Rid = 80,
    [double]$Espace = 5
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
$prefixe = 'Base AD'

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

if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) { Stop-Inconnu 'module ActiveDirectory absent de ce serveur' }
Import-Module ActiveDirectory -WarningAction SilentlyContinue

if ((Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole -lt 4) { Stop-Inconnu 'a executer sur un controleur de domaine' }
$domaine = Get-ADDomain
$partition = $domaine.DistinguishedName; $jours = -1
# dsaSignature nait a la premiere sauvegarde de l'etat du systeme, puis change a chacune
$trace = Get-ADReplicationAttributeMetadata -Object $partition -Server $env:COMPUTERNAME -Properties dsaSignature -ErrorAction SilentlyContinue | Where-Object { $_.AttributeName -eq 'dsaSignature' } | Select-Object -First 1
if ($trace) {
    $jours = [math]::Floor(((Get-Date) - $trace.LastOriginatingChangeTime).TotalDays)
    Compare-Seuil $jours $Warning $Critical "annuaire sauvegarde il y a $jours j"
    Add-Mesure 'age_sauvegarde' $jours '' $Warning $Critical
} else { Add-Probleme $ETAT_CRITICAL 'annuaire jamais sauvegarde' }
$corbeille = Get-ADOptionalFeature -Filter 'Name -eq "Recycle Bin Feature"'
if (@($corbeille.EnabledScopes).Count -eq 0) { Add-Probleme $ETAT_WARNING 'corbeille Active Directory desactivee' }
$gestion = Get-ADObject -Identity "CN=RID Manager`$,CN=System,$partition" -Properties rIDAvailablePool -Server $domaine.RIDMaster
$total = [math]::Floor([double]$gestion.rIDAvailablePool / 4294967296); $pris = [int64]$gestion.rIDAvailablePool % 4294967296
$part = [math]::Round($pris * 100 / $total, 2)
Compare-Seuil $part $Rid -1 "identifiants RID consommes a $part %"
$chemin = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\NTDS\Parameters').'DSA Database file'
$taille = (Get-Item -LiteralPath $chemin).Length
$volume = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID = '$($chemin.Substring(0, 2))'"
$libre = [math]::Round($volume.FreeSpace / 1GB, 1)
Compare-Seuil $libre -1 $Espace "plus que $libre Go libres pour la base" -Minimum
Add-Mesure 'taille_base' $taille 'B'
Add-Mesure 'rid_consommes' $part '%' $Rid
Write-Conclusion "annuaire sauvegarde il y a $jours j, base de $(Format-Taille $taille), corbeille active, RID consommes a $part %"
