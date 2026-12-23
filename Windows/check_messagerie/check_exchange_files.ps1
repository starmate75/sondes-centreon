#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_exchange_files.ps1
# Description : Surveille le transport d'un serveur Exchange : files de
#               messages en attente, destinations en échec, contre-pression et
#               services arrêtés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_exchange_files.ps1 [-Warning <n>] [-Critical <n>]
#               [-Poison <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le disque se remplit ou que la mémoire manque, Exchange ralentit puis
# refuse le courrier entrant : c'est la contre-pression. Les utilisateurs
# envoient toujours, ne reçoivent plus rien, et les expéditeurs n'ont un
# message d'erreur que deux jours plus tard.
#
# Droits : membre du groupe View-Only Organization Management
#
# Contrôles :
#   - service Exchange requis arrêté → CRITICAL, avec son nom
#   - messages en attente, toutes files confondues ≥ -Warning / -Critical
#     (défaut 50 / 500), avec la destination la plus chargée
#   - file en attente de nouvel essai → WARNING, avec la dernière erreur
#   - messages empoisonnés ≥ -Poison (défaut 1) → WARNING
#   - contre-pression signalée dans la dernière heure (événements 15004 et
#     15006) → CRITICAL
#
# Paramètres :
#   -Warning : Messages en attente avant WARNING (défaut 50)
#   -Critical : Messages en attente avant CRITICAL (défaut 500)
#   -Poison : Messages en quarantaine (file des messages empoisonnés) avant
#       WARNING (défaut 1)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_exchange_files.ps1
#
#   Serveur relayant des envois en nombre :
#   .\check_exchange_files.ps1 -Warning 2000 -Critical 10000
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_exchange_files = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_exchange_files.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_exchange_files
# =============================================================================

param(
    [double]$Warning = 50,
    [double]$Critical = 500,
    [double]$Poison = 1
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
$prefixe = 'Transport Exchange'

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

$ajout = 'Microsoft.Exchange.Management.PowerShell.SnapIn'
if (-not (Get-PSSnapin -Registered -Name $ajout -ErrorAction SilentlyContinue)) { Stop-Inconnu 'outils de gestion Exchange absents de ce serveur' }
Add-PSSnapin $ajout
foreach ($r in @(Test-ServiceHealth -Server $env:COMPUTERNAME)) { foreach ($s in $r.ServicesNotRunning) { Add-Probleme $ETAT_CRITICAL "service $s arrete ($($r.Role))" } }
$files = @(Get-Queue -Server $env:COMPUTERNAME); $attente = 0; $empoisonnes = 0
foreach ($f in $files) {
    if ("$($f.Identity)" -match '\\Shadow\\') { continue }
    if ("$($f.Identity)" -match '\\Poison$') { $empoisonnes = [int]$f.MessageCount; continue }
    $attente += [int]$f.MessageCount
    if ("$($f.Status)" -eq 'Retry' -and $f.MessageCount -gt 0) { Add-Probleme $ETAT_WARNING "$($f.NextHopDomain) : $($f.MessageCount) message(s) en attente ($("$($f.LastError)" -replace '^(.{0,90}).*$', '$1'))" }
}
$premiere = $files | Where-Object { "$($_.Identity)" -notmatch '\\Shadow\\|\\Poison$' } | Sort-Object MessageCount -Descending | Select-Object -First 1
Compare-Seuil $attente $Warning $Critical "$attente messages en attente$(if ($premiere) { ", surtout vers $($premiere.NextHopDomain)" })"
Compare-Seuil $empoisonnes $Poison -1 "$empoisonnes message(s) empoisonne(s)"
$pression = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'MSExchangeTransport'; Id = 15004, 15006; StartTime = (Get-Date).AddHours(-1) } -ErrorAction SilentlyContinue)
if ($pression.Count -gt 0) { Add-Probleme $ETAT_CRITICAL 'contre-pression : le transport ralentit ou refuse le courrier, ressources epuisees' }
Add-Mesure 'messages_en_attente' $attente '' $Warning $Critical
Add-Mesure 'messages_empoisonnes' $empoisonnes '' $Poison
Write-Conclusion "$attente message(s) en attente dans $($files.Count) file(s)"
