#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ad_comptes.ps1
# Description : Surveille les comptes d'un domaine Active Directory :
#               verrouillages, mots de passe expirés ou sans expiration,
#               comptes dormants et âge du compte krbtgt
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_ad_comptes.ps1 [-Warning <n>] [-Critical <n>]
#               [-Dormants <n>] [-DormantsMax <n>] [-SansExpirationMax <n>]
#               [-Krbtgt <n>] [-Exclure <texte>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Vingt comptes verrouillés d'un coup, c'est une attaque par essais de mots de
# passe, ou un vieux téléphone qui insiste. Quant à krbtgt, son mot de passe
# signe tous les tickets du domaine : celui qui l'a volé une fois entre à
# volonté, jusqu'à ce qu'on le change deux fois.
#
# Droits : lecture de l'annuaire, donc tout compte du domaine
#
# Contrôles :
#   - comptes verrouillés ≥ -Warning / -Critical (défaut 5 / 20), avec les
#     premiers noms
#   - mot de passe de krbtgt plus vieux que -Krbtgt jours (défaut 365) →
#     WARNING
#   - comptes actifs dormants ≥ -DormantsMax, ou à mot de passe sans expiration
#     ≥ -SansExpirationMax → WARNING, si demandés
#   - compte actif sans mot de passe exigé → CRITICAL
#
# Paramètres :
#   -Warning : Comptes verrouillés avant WARNING (défaut 5)
#   -Critical : Comptes verrouillés avant CRITICAL (défaut 20)
#   -Dormants : Jours sans connexion au-delà desquels un compte est dormant
#       (défaut 90)
#   -DormantsMax : Comptes dormants actifs avant WARNING (défaut : comptés, non
#       jugés)
#   -SansExpirationMax : Comptes dont le mot de passe n'expire jamais avant
#       WARNING (défaut : comptés, non jugés)
#   -Krbtgt : Âge du mot de passe de krbtgt avant WARNING, en jours (défaut
#       365)
#   -Exclure : Comptes à ignorer, expression régulière
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_ad_comptes.ps1
#
#   Domaine tenu de près :
#   .\check_ad_comptes.ps1 -Warning 2 -DormantsMax 10 -SansExpirationMax 5
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_ad_comptes = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_ad_comptes.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_ad_comptes
# =============================================================================

param(
    [double]$Warning = 5,
    [double]$Critical = 20,
    [double]$Dormants = 90,
    [double]$DormantsMax = -1,
    [double]$SansExpirationMax = -1,
    [double]$Krbtgt = 365,
    [string]$Exclure = '^krbtgt'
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
$prefixe = 'Comptes AD'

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

if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) { Stop-Inconnu 'module ActiveDirectory absent de ce serveur' }
Import-Module ActiveDirectory -WarningAction SilentlyContinue

$verrouilles = @(Search-ADAccount -LockedOut -UsersOnly | Where-Object { $_.Enabled -and $_.SamAccountName -notmatch $Exclure })
$actifs = @(Get-ADUser -Filter 'Enabled -eq $true' -Properties LastLogonTimestamp, PasswordNeverExpires, PasswordNotRequired, PasswordExpired, WhenCreated | Where-Object { $_.SamAccountName -notmatch $Exclure })
if ($actifs.Count -eq 0) { Stop-Inconnu 'aucun compte lisible dans l annuaire' }
$limite = (Get-Date).AddDays(-$Dormants)
# lastLogonTimestamp n'est replique que tous les 9 a 14 jours : assez precis pour un seuil en mois
$endormis = @($actifs | Where-Object { $_.WhenCreated -lt $limite -and (-not $_.LastLogonTimestamp -or [DateTime]::FromFileTime($_.LastLogonTimestamp) -lt $limite) })
$eternels = @($actifs | Where-Object { $_.PasswordNeverExpires })
$sansMotDePasse = @($actifs | Where-Object { $_.PasswordNotRequired })
$expires = @($actifs | Where-Object { $_.PasswordExpired })
$cle = Get-ADUser -Identity krbtgt -Properties PasswordLastSet
$age = -1; if ($cle.PasswordLastSet) { $age = [math]::Floor(((Get-Date) - $cle.PasswordLastSet).TotalDays) }
Compare-Seuil $verrouilles.Count $Warning $Critical "$($verrouilles.Count) compte(s) verrouille(s) : $(($verrouilles | Select-Object -First 5 | ForEach-Object { $_.SamAccountName }) -join ', ')"
if ($sansMotDePasse.Count -gt 0) { Add-Probleme $ETAT_CRITICAL "$($sansMotDePasse.Count) compte(s) sans mot de passe exige : $(($sansMotDePasse | Select-Object -First 5 | ForEach-Object { $_.SamAccountName }) -join ', ')" }
Compare-Seuil $age $Krbtgt -1 "mot de passe de krbtgt vieux de $age j"
Compare-Seuil $endormis.Count $DormantsMax -1 "$($endormis.Count) compte(s) actif(s) sans connexion depuis $Dormants j"
Compare-Seuil $eternels.Count $SansExpirationMax -1 "$($eternels.Count) compte(s) dont le mot de passe n expire jamais"
Add-Mesure 'comptes_actifs' $actifs.Count
Add-Mesure 'comptes_verrouilles' $verrouilles.Count '' $Warning $Critical
Add-Mesure 'comptes_dormants' $endormis.Count '' $DormantsMax
Add-Mesure 'mots_de_passe_expires' $expires.Count
Add-Mesure 'mots_de_passe_sans_expiration' $eternels.Count '' $SansExpirationMax
Add-Mesure 'age_krbtgt' $age '' $Krbtgt
Write-Conclusion "$($actifs.Count) compte(s) actif(s), $($verrouilles.Count) verrouille(s), $($endormis.Count) dormant(s), $($eternels.Count) sans expiration, krbtgt change il y a $age j"
