#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rds_licences.ps1
# Description : Contrôle les licences d'un serveur de bureau à distance (RDS) :
#               période de grâce qui se termine, serveur de licences
#               injoignable et licences épuisées
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_rds_licences.ps1 [-Warning <n>] [-Critical <n>]
#               [-Part <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un serveur RDS sans licences marche parfaitement pendant 120 jours. Le cent
# vingt et unième, il refuse tout le monde sauf l'administrateur, qui se
# connecte et ne comprend pas. Même chose si le serveur de licences a été
# éteint avec l'ancien contrôleur de domaine.
#
# Droits : administrateur
#
# Contrôles :
#   - période de grâce : jours restants sous -Warning / -Critical (défaut 30 /
#     7), ou terminée → CRITICAL
#   - mode de licence non configuré, ou aucun serveur de licences → WARNING
#   - serveur de licences injoignable → CRITICAL
#   - serveur de licences : licences attribuées ≥ -Part % (défaut 90) → WARNING
#   - serveur sans rôle RDS : UNKNOWN
#
# Paramètres :
#   -Warning : Jours de grâce restants avant WARNING (défaut 30)
#   -Critical : Jours de grâce restants avant CRITICAL (défaut 7)
#   -Part : Licences attribuées avant WARNING, en %, sur le serveur de licences
#       (défaut 90)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_rds_licences.ps1
#
#   Prévenir deux mois avant la fin de la grâce :
#   .\check_rds_licences.ps1 -Warning 60 -Critical 15
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_rds_licences = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_rds_licences.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_rds_licences
# =============================================================================

param(
    [double]$Warning = 30,
    [double]$Critical = 7,
    [double]$Part = 90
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
$prefixe = 'Licences RDS'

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

$reglage = Get-CimInstance -Namespace 'root\cimv2\TerminalServices' -ClassName Win32_TerminalServiceSetting
$hote = $reglage.TerminalServerMode -eq 1; $detail = @()
$licences = Get-Service -Name TermServLicensing -ErrorAction SilentlyContinue
if (-not $hote -and -not $licences) { Stop-Inconnu 'ni hote de session ni serveur de licences RDS sur cette machine' }
if ($hote) {
    $serveurs = @((Invoke-CimMethod -InputObject $reglage -MethodName GetSpecifiedLicenseServerList).SpecifiedLSList | Where-Object { $_ })
    $grace = Invoke-CimMethod -InputObject $reglage -MethodName GetGracePeriodDays -ErrorAction SilentlyContinue
    $modes = @{ 2 = 'par appareil'; 4 = 'par utilisateur' }; $mode = [int]$reglage.LicensingType
    if (-not $modes.ContainsKey($mode)) { Add-Probleme $ETAT_WARNING 'mode de licence non configure' } else { $detail += "licences $($modes[$mode])" }
    if ($serveurs.Count -eq 0) { Add-Probleme $ETAT_WARNING 'aucun serveur de licences designe' }
    foreach ($s in $serveurs) {
        $etatServeur = (Invoke-CimMethod -InputObject $reglage -MethodName GetTStoLSConnectivityStatus -Arguments @{ ServerName = $s }).TsToLsConnectivityStatus
        if ($etatServeur -ne 1) { Add-Probleme $ETAT_CRITICAL "serveur de licences $s injoignable ou refuse (etat $etatServeur)" } else { $detail += "serveur $s joint" }
    }
    # Sans objet des que des licences sont servies
    if ($grace -and ($serveurs.Count -eq 0 -or $problemes.Count -gt 0)) {
        $jours = [int]$grace.DaysLeft; $detail += "$jours j de grace"
        if ($jours -le 0) { Add-Probleme $ETAT_CRITICAL 'periode de grace terminee, connexions refusees' } else { Compare-Seuil $jours $Warning $Critical "periode de grace terminee dans $jours j" -Minimum }
        Add-Mesure 'jours_de_grace' $jours
    }
}
if ($licences) {
    if ($licences.Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service de licences (TermServLicensing) arrete' }
    else {
        foreach ($k in Get-CimInstance -ClassName Win32_TSLicenseKeyPack | Where-Object { $_.KeyPackType -notin 5, 6 -and $_.TotalLicenses -gt 0 -and $_.TotalLicenses -lt 4294967295 }) {
            $p = [math]::Round($k.IssuedLicenses * 100 / $k.TotalLicenses)
            Compare-Seuil $p $Part -1 "$($k.IssuedLicenses) licences attribuees sur $($k.TotalLicenses) ($($k.ProductVersion))"
            Add-Mesure "licences_$($k.KeyPackId)" $k.IssuedLicenses; $detail += "$($k.IssuedLicenses)/$($k.TotalLicenses) $($k.ProductVersion)"
        }
        $activation = Get-CimInstance -ClassName Win32_TSLicenseServer -ErrorAction SilentlyContinue
        if ($activation) { $r = Invoke-CimMethod -InputObject $activation -MethodName GetActivationStatus; if ($r.ActivationStatus -ne 0) { Add-Probleme $ETAT_WARNING 'serveur de licences non active aupres de Microsoft' } }
    }
}
Write-Conclusion ($detail -join ', ')
