#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_adcs.ps1
# Description : Contrôle une autorité de certification Windows (AD CS) :
#               service, certificat de l'autorité, listes de révocation
#               publiées et demandes en attente
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_adcs.ps1 [-Warning <n>] [-Critical <n>] [-Liste <n>]
#               [-Attente <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La liste de révocation expire un dimanche : lundi, plus de VPN, plus de
# Wi-Fi, plus d'ouverture de session par carte, et tous les certificats sont
# valables. Le service tourne, il n'a simplement pas pu écrire dans le partage
# ou sur le serveur web où elle est attendue.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - service CertSvc arrêté ou muet → CRITICAL
#   - certificat de l'autorité expirant sous -Warning / -Critical jours (défaut
#     90 / 30)
#   - liste de révocation expirée ou expirant sous -Liste heures (défaut 24) →
#     CRITICAL
#   - demandes en attente ≥ -Attente → WARNING, si demandé
#
# Paramètres :
#   -Warning : Validité restante du certificat de l'autorité avant WARNING, en
#       jours (défaut 90)
#   -Critical : Validité restante du certificat de l'autorité avant CRITICAL,
#       en jours (défaut 30)
#   -Liste : Validité restante d'une liste de révocation avant CRITICAL, en
#       heures (défaut 24)
#   -Attente : Demandes de certificat en attente avant WARNING (défaut : aucun)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_adcs.ps1
#
#   Autorité racine, liste annuelle :
#   .\check_adcs.ps1 -Liste 720 -Warning 730 -Critical 365
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_adcs = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_adcs.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_adcs
# =============================================================================

param(
    [double]$Warning = 90,
    [double]$Critical = 30,
    [double]$Liste = 24,
    [double]$Attente = -1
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
$prefixe = 'Autorite de certification'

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

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

$service = Get-Service -Name CertSvc -ErrorAction SilentlyContinue
if (-not $service) { Stop-Inconnu 'aucune autorite de certification sur ce serveur' }
$base = 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration'; $nom = (Get-ItemProperty $base).Active
if ($service.Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL "autorite $nom : service CertSvc arrete" }
else { [void](& "$env:SystemRoot\System32\certutil.exe" -ping 2>&1); if ($LASTEXITCODE -ne 0) { Add-Probleme $ETAT_CRITICAL "autorite $nom : le service ne repond pas" } }
# Le certificat courant est le dernier de la liste des empreintes
$empreinte = "$(@((Get-ItemProperty "$base\$nom").CACertHash | Where-Object { $_ -ne '-' })[-1])" -replace '\s', ''
$certificat = Get-ChildItem Cert:\LocalMachine\My, Cert:\LocalMachine\CA, Cert:\LocalMachine\Root | Where-Object { $_.Thumbprint -eq $empreinte } | Select-Object -First 1
$jours = -1
if ($certificat) { $jours = [math]::Floor(($certificat.NotAfter - (Get-Date)).TotalDays); Compare-Seuil $jours $Warning $Critical "certificat de l autorite $nom valable encore $jours j" -Minimum; Add-Mesure 'jours_restants' $jours }
else { Add-Probleme $ETAT_INCONNU "certificat de l autorite $nom introuvable" }
$dossier = "$env:SystemRoot\System32\CertSrv\CertEnroll"; $listes = 0; $moins = $null
foreach ($f in @(Get-ChildItem -LiteralPath $dossier -Filter '*.crl' -ErrorAction SilentlyContinue)) {
    $octets = [IO.File]::ReadAllBytes($f.FullName)
    # Les deux dates d'une CRL se suivent : la seconde est « nextUpdate » (UTCTime, etiquette 0x17, 13 caracteres)
    $dates = @()
    for ($i = 0; $i -lt [math]::Min($octets.Length - 16, 2000) -and $dates.Count -lt 2; $i++) {
        if ($octets[$i] -eq 0x17 -and $octets[$i + 1] -eq 13 -and $octets[$i + 14] -eq 0x5A) { $dates += [DateTime]::ParseExact([Text.Encoding]::ASCII.GetString($octets, $i + 2, 12), 'yyMMddHHmmss', $null, 'AssumeUniversal, AdjustToUniversal') }
    }
    if ($dates.Count -lt 2) { Add-Probleme $ETAT_INCONNU "liste $($f.Name) illisible"; continue }
    $listes++; $heures = [math]::Round(($dates[1] - [DateTime]::UtcNow).TotalHours, 1)
    if ($null -eq $moins -or $heures -lt $moins) { $moins = $heures }
    if ($heures -lt 0) { Add-Probleme $ETAT_CRITICAL "liste $($f.Name) expiree depuis $(Format-Duree (-$heures * 3600)), certificats refuses" }
    elseif ($heures -lt $Liste) { Add-Probleme $ETAT_CRITICAL "liste $($f.Name) expire dans $(Format-Duree ($heures * 3600))" }
}
if ($listes -eq 0) { Add-Probleme $ETAT_CRITICAL 'aucune liste de revocation publiee' } else { Add-Mesure 'heures_liste' ([math]::Max(0, $moins)) }
$enAttente = 0
if ($service.Status -eq 'Running') {
    $lignes = @(& "$env:SystemRoot\System32\certutil.exe" -view -restrict 'Disposition=9' -out RequestID csv 2>$null)
    if ($LASTEXITCODE -eq 0) { $enAttente = @($lignes | Where-Object { $_ -match '^"?\d' }).Count; Compare-Seuil $enAttente $Attente -1 "$enAttente demande(s) de certificat en attente"; Add-Mesure 'demandes_en_attente' $enAttente '' $Attente }
}
Write-Conclusion "autorite $nom, certificat valable encore $jours j, $listes liste(s) de revocation, la premiere a renouveler dans $(Format-Duree ([math]::Max(0, [double]$moins) * 3600))"
