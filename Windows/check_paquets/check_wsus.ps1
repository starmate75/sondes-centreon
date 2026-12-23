#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wsus.ps1
# Description : Surveille un serveur WSUS : synchronisation avec Microsoft,
#               postes muets et postes en échec
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_wsus.ps1 [-Warning <n>] [-Critical <n>] [-Jours <n>]
#               [-Muets <n>] [-Echecs <n>] [-Port <n>] [-Https]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# WSUS meurt lentement : la base grossit, l'interface expire, puis les postes
# cessent de rapporter. Le tableau de bord reste au vert, puisqu'il ne compte
# que les postes qui lui parlent.
#
# Droits : membre du groupe WSUS Administrators ou WSUS Reporters
#
# Contrôles :
#   - service WsusService arrêté ou serveur muet → CRITICAL
#   - dernière synchronisation en échec → CRITICAL ; plus vieille que -Warning
#     / -Critical heures (défaut 30 / 78)
#   - postes sans rapport depuis -Jours jours ≥ -Muets % (défaut 10) → WARNING
#   - postes avec une mise à jour en échec ≥ -Echecs % (défaut 10) → WARNING
#
# Paramètres :
#   -Warning : Âge de la dernière synchronisation réussie avant WARNING, en
#       heures (défaut 30)
#   -Critical : Âge de la dernière synchronisation réussie avant CRITICAL, en
#       heures (défaut 78)
#   -Jours : Jours sans rapport au-delà desquels un poste est muet (défaut 30)
#   -Muets : Postes muets avant WARNING, en % (défaut 10)
#   -Echecs : Postes avec une mise à jour en échec avant WARNING, en % (défaut
#       10)
#   -Port : Port de WSUS (défaut 8530 ; 8531 en HTTPS)
#   -Https : HTTPS
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_wsus.ps1
#
#   Synchronisation hebdomadaire :
#   .\check_wsus.ps1 -Warning 170 -Critical 340
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_wsus = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_wsus.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_wsus
# =============================================================================

param(
    [double]$Warning = 30,
    [double]$Critical = 78,
    [double]$Jours = 30,
    [double]$Muets = 10,
    [double]$Echecs = 10,
    [int]$Port = 8530,
    [switch]$Https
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
$prefixe = 'WSUS'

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

if (-not (Get-Module -ListAvailable -Name UpdateServices)) { Stop-Inconnu 'module UpdateServices absent de ce serveur' }
Import-Module UpdateServices -WarningAction SilentlyContinue

if ((Get-Service -Name WsusService).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service WsusService arrete'; Write-Conclusion '' }
# L'API de WSUS refuse la culture invariante ; en-US garde le point decimal
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]'en-US'
try { $wsus = Get-WsusServer -Name $env:COMPUTERNAME -PortNumber $Port -UseSsl:$Https } catch { Add-Probleme $ETAT_CRITICAL "WSUS ne repond pas sur le port $Port ($($_.Exception.Message))"; Write-Conclusion '' }
$abonnement = $wsus.GetSubscription(); $derniere = $abonnement.GetLastSynchronizationInfo()
if ($derniere.EndTime -and $derniere.EndTime.Year -gt 2000 -and "$($derniere.Result)" -eq 'Failed') { Add-Probleme $ETAT_CRITICAL "derniere synchronisation en echec ($($derniere.Error) $($derniere.ErrorText))" }
$reussie = $null
foreach ($s in $abonnement.GetSynchronizationHistory()) { if ("$($s.Result)" -eq 'Succeeded' -and (-not $reussie -or $s.EndTime -gt $reussie)) { $reussie = $s.EndTime } }
$suite = 'jamais synchronise'
if ($reussie) {
    $heures = ([DateTime]::UtcNow - $reussie).TotalHours; $suite = "synchronise il y a $(Format-Duree ($heures * 3600))"
    Compare-Seuil ([math]::Round($heures, 1)) $Warning $Critical "derniere synchronisation reussie il y a $(Format-Duree ($heures * 3600))"
    Add-Mesure 'age_synchronisation' ([math]::Round($heures * 3600)) 's' ($Warning * 3600) ($Critical * 3600)
} else { Add-Probleme $ETAT_CRITICAL 'aucune synchronisation reussie' }
$portee = New-Object Microsoft.UpdateServices.Administration.ComputerTargetScope
$total = $wsus.GetComputerTargetCount($portee)
$portee.ToLastReportedStatusTime = [DateTime]::UtcNow.AddDays(-$Jours); $silencieux = $wsus.GetComputerTargetCount($portee)
$etatServeur = $wsus.GetStatus(); $rates = $etatServeur.ComputerTargetsWithUpdateErrorsCount
if ($total -gt 0) {
    Compare-Seuil ([math]::Round($silencieux * 100 / $total)) $Muets -1 "$silencieux poste(s) sur $total sans rapport depuis $Jours j"
    Compare-Seuil ([math]::Round($rates * 100 / $total)) $Echecs -1 "$rates poste(s) sur $total avec une mise a jour en echec"
}
Add-Mesure 'postes' $total
Add-Mesure 'postes_muets' $silencieux
Add-Mesure 'postes_en_echec' $rates
Write-Conclusion "$suite, $total poste(s) dont $silencieux muet(s) et $rates en echec"
