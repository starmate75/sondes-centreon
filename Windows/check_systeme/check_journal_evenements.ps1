#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_journal_evenements.ps1
# DESCRIPTION : Compte les événements critiques et les erreurs d'un journal
#               Windows sur une fenêtre glissante, avec filtrage par
#               identifiant et par source, et détaille les plus fréquents
# USAGE       : check_journal_evenements.ps1 [-Journal <nom>] [-Minutes <n>]
#               [-Ids <liste>] [-Sources <regex>] [-ExclureIds <liste>]
#               [-Warning <n>] [-Critical <n>] [-Niveaux <liste>]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Comportement par défaut, calibré sur un serveur sain : un événement de
# niveau Critique (1) dans le journal Système suffit au CRITICAL (arrêt
# brutal 41, BugCheck 1001, perte de disque) ; les erreurs (niveau 2) ne
# passent en WARNING qu'à partir de 5 sur la fenêtre, un Windows en produisant
# toujours quelques-unes isolées. Les erreurs de bruit connues sont exclues
# d'office : DCOM 10016/10010 (permissions d'activation, sans effet) et
# Schannel 36874/36887/36888 (clients TLS refusés, journalisés à chaque
# poignée de main ratée).
#
# Avec -Ids, seul ce qui est demandé est compté, tous niveaux confondus, et
# -Warning / -Critical portent sur ce compte : c'est le mode « événement
# métier » (ex. 7031 service planté, 2013 disque presque plein, 1311 et 2042
# pour la réplication AD).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut (Système, 60 minutes) :
#   .\check_journal_evenements.ps1
#
#   Services plantés (7031, 7034) dans les 30 dernières minutes :
#   .\check_journal_evenements.ps1 -Ids 7031,7034 -Minutes 30 -Warning 1 -Critical 3
#
#   Erreurs d'une application dans le journal Application :
#   .\check_journal_evenements.ps1 -Journal Application -Sources '^MonAppli' -Warning 1 -Critical 10
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_journal = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_journal_evenements.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_journal
# =============================================================================

param(
    [string]$Journal     = 'System',
    [int]$Minutes        = 60,
    [int[]]$Ids          = @(),
    [string]$Sources     = '',
    [int[]]$ExclureIds   = @(10016, 10010, 36874, 36887, 36888),
    [int[]]$Niveaux      = @(1, 2),
    [int]$Warning        = -1,
    [int]$Critical       = -1,
    [int]$MaxDetail      = 10
)

Set-StrictMode -Version 2.0
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ETAT_OK       = 0
$ETAT_WARNING  = 1
$ETAT_CRITICAL = 2
$ETAT_INCONNU  = 3

# Ecrit la sortie au format Nagios puis termine avec le code correspondant
function Write-Sortie {
    param([int]$Code, [string]$Ligne, [string]$Perfdata = '', [string[]]$Detail = @())

    $sortie = $Ligne
    if ($Perfdata -ne '') { $sortie = "$Ligne | $Perfdata" }
    Write-Output $sortie
    foreach ($d in $Detail) { Write-Output $d }
    exit $Code
}

$filtre = @{ LogName = $Journal; StartTime = (Get-Date).AddMinutes(-$Minutes) }
if ($Ids.Count -gt 0) {
    $filtre['Id'] = $Ids
} else {
    $filtre['Level'] = $Niveaux
}

try {
    $evenements = @(Get-WinEvent -FilterHashtable $filtre -ErrorAction Stop)
} catch [System.Exception] {
    # Aucun evenement : Get-WinEvent leve une exception au lieu de rendre un tableau vide
    if ($_.FullyQualifiedErrorId -match 'NoMatchingEventsFound') {
        $evenements = @()
    } else {
        Write-Sortie -Code $ETAT_INCONNU -Ligne ("UNKNOWN - Lecture du journal {0} impossible : {1}" -f $Journal, $_.Exception.Message)
    }
}

if ($Ids.Count -eq 0 -and $ExclureIds.Count -gt 0) {
    $evenements = @($evenements | Where-Object { $ExclureIds -notcontains $_.Id })
}
if ($Sources -ne '') {
    $evenements = @($evenements | Where-Object { $_.ProviderName -match $Sources })
}

$critiques = @($evenements | Where-Object { $_.Level -eq 1 }).Count
$erreurs   = @($evenements | Where-Object { $_.Level -eq 2 }).Count
$total     = $evenements.Count

# Regroupe par source et identifiant, du plus frequent au moins frequent
$groupes = @($evenements | Group-Object -Property ProviderName, Id | Sort-Object -Property Count -Descending)
$detail = @()
foreach ($g in ($groupes | Select-Object -First $MaxDetail)) {
    $dernier = $g.Group | Sort-Object -Property TimeCreated -Descending | Select-Object -First 1
    $message = ''
    if ($dernier.Message) { $message = ($dernier.Message -split "`r?`n")[0] }
    if ($message.Length -gt 120) { $message = $message.Substring(0, 120) }
    $detail += ('{0} x {1} id {2}, dernier {3:dd/MM HH:mm} : {4}' -f $g.Count, $dernier.ProviderName, $dernier.Id, $dernier.TimeCreated, $message)
}
$resume = (($groupes | Select-Object -First 3) | ForEach-Object { '{0} id {1} ({2})' -f $_.Group[0].ProviderName, $_.Group[0].Id, $_.Count }) -join ', '

if ($Ids.Count -gt 0 -or $Sources -ne '') {
    # Mode cible : les seuils portent sur le total retenu
    $w = $Warning;  if ($w -lt 0) { $w = 1 }
    $c = $Critical; if ($c -lt 0) { $c = 1 }
    $perfdata = "'evenements'=$total;$w;$c;0"
    if ($total -ge $c) { Write-Sortie -Code $ETAT_CRITICAL -Ligne "CRITICAL - $Journal : $total evenement(s) en $Minutes min : $resume" -Perfdata $perfdata -Detail $detail }
    if ($total -ge $w) { Write-Sortie -Code $ETAT_WARNING -Ligne "WARNING - $Journal : $total evenement(s) en $Minutes min : $resume" -Perfdata $perfdata -Detail $detail }
    Write-Sortie -Code $ETAT_OK -Ligne "OK - $Journal : aucun evenement cible en $Minutes min" -Perfdata $perfdata
}

$w = $Warning;  if ($w -lt 0) { $w = 5 }
$c = $Critical; if ($c -lt 0) { $c = 0 }
$perfdata = "'critiques'=$critiques;;1;0 'erreurs'=$erreurs;$w;;0"

if ($critiques -gt 0 -or ($c -gt 0 -and $erreurs -ge $c)) {
    Write-Sortie -Code $ETAT_CRITICAL -Ligne "CRITICAL - $Journal : $critiques critique(s), $erreurs erreur(s) en $Minutes min : $resume" -Perfdata $perfdata -Detail $detail
}
if ($erreurs -ge $w) {
    Write-Sortie -Code $ETAT_WARNING -Ligne "WARNING - $Journal : $erreurs erreur(s) en $Minutes min : $resume" -Perfdata $perfdata -Detail $detail
}
$texte = "OK - $Journal : aucun evenement critique, $erreurs erreur(s) en $Minutes min (seuil $w)"
Write-Sortie -Code $ETAT_OK -Ligne $texte -Perfdata $perfdata -Detail $detail
