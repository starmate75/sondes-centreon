#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cartes_reseau_windows.ps1
# Description : Contrôle les cartes réseau d'un serveur Windows : lien coupé,
#               vitesse négociée, erreurs et agrégats (teaming) dégradés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_cartes_reseau_windows.ps1 [-Vitesse <n>]
#               [-Attendues <liste>] [-Exclure <texte>] [-Erreurs <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une équipe de deux cartes continue avec une seule : l'icône reste verte. Et
# une carte à 1 Gbit/s retombée à 100 Mbit/s après un changement de câble ne se
# voit qu'à la durée des sauvegardes.
#
# Contrôles :
#   - carte exigée absente ou sans lien → CRITICAL ; carte activée sans lien →
#     WARNING
#   - vitesse négociée < -Vitesse Mbit/s (défaut 1000) → WARNING
#   - agrégat dégradé → WARNING, arrêté → CRITICAL
#   - paquets rejetés ou erronés ≥ -Erreurs % (défaut 0,1) → WARNING
#
# Paramètres :
#   -Vitesse : Vitesse minimale en Mbit/s avant WARNING (défaut 1000)
#   -Attendues : Cartes exigées, séparées par des virgules (défaut : toutes les
#       cartes activées)
#   -Exclure : Cartes à ignorer, expression régulière sur le nom ou la
#       description
#   -Erreurs : Paquets rejetés ou erronés avant WARNING, en % depuis le
#       démarrage (défaut 0.1)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_cartes_reseau_windows.ps1
#
#   Deux cartes de production à 10 Gbit/s :
#   .\check_cartes_reseau_windows.ps1 -Attendues LAN1,LAN2 -Vitesse 10000
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_cartes_reseau_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_cartes_reseau_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_cartes_reseau_windows
# =============================================================================

param(
    [double]$Vitesse = 1000,
    [string[]]$Attendues = @(),
    [string]$Exclure = '(Loopback|Bluetooth|Wi-Fi Direct|WAN Miniport|Kernel Debug|isatap|Teredo)',
    [double]$Erreurs = 0.1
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
$prefixe = 'Cartes reseau'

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

# Lancé par -File, PowerShell reçoit la liste en une seule chaîne
$Attendues = @($Attendues | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if (-not (Get-Module -ListAvailable -Name NetAdapter)) { Stop-Inconnu 'module NetAdapter absent de ce serveur' }
Import-Module NetAdapter -WarningAction SilentlyContinue

$cartes = @(Get-NetAdapter -IncludeHidden:$false | Where-Object { "$($_.AdminStatus)" -eq 'Up' -and (-not $Exclure -or ($_.Name -notmatch $Exclure -and $_.InterfaceDescription -notmatch $Exclure)) })
foreach ($a in $Attendues) { if (@($cartes | Where-Object { $_.Name -eq $a }).Count -eq 0) { Add-Probleme $ETAT_CRITICAL "carte $a absente ou desactivee" } }
$detail = @()
foreach ($c in $cartes) {
    $exigee = $Attendues -contains $c.Name
    if ($Attendues.Count -gt 0 -and -not $exigee) { continue }
    if ("$($c.Status)" -ne 'Up') { $n = $ETAT_WARNING; if ($exigee) { $n = $ETAT_CRITICAL }; Add-Probleme $n "carte $($c.Name) sans lien ($($c.Status))"; continue }
    $debit = [math]::Round([double]$c.ReceiveLinkSpeed / 1000000); $detail += "$($c.Name) a $debit Mbit/s"
    Compare-Seuil $debit $Vitesse -1 "carte $($c.Name) a $debit Mbit/s" -Minimum
    $s = $c | Get-NetAdapterStatistics -ErrorAction SilentlyContinue
    if ($s) {
        $paquets = [double]$s.ReceivedUnicastPackets + [double]$s.SentUnicastPackets; $rates = 0
        foreach ($p in 'ReceivedDiscardedPackets', 'ReceivedPacketErrors', 'OutboundDiscardedPackets', 'OutboundPacketErrors') { if ($null -ne $s.$p) { $rates += [double]$s.$p } }
        $part = 0; if ($paquets -gt 100000) { $part = [math]::Round($rates * 100 / $paquets, 3) }
        Compare-Seuil $part $Erreurs -1 "carte $($c.Name) : $part % de paquets perdus ($rates)"
        Add-Mesure "paquets_perdus_$($c.Name)" $part '%' $Erreurs
    }
}
$equipes = @()
if (Get-Command Get-NetLbfoTeam -ErrorAction SilentlyContinue) {
    $equipes = @(Get-NetLbfoTeam -ErrorAction SilentlyContinue)
    foreach ($e in $equipes) {
        if ("$($e.Status)" -eq 'Up') { continue }
        $n = $ETAT_WARNING; if ("$($e.Status)" -eq 'Down') { $n = $ETAT_CRITICAL }
        $mortes = @(Get-NetLbfoTeamMember -Team $e.Name | Where-Object { "$($_.OperationalStatus)" -ne 'Active' -and "$($_.OperationalStatus)" -ne 'Standby' } | ForEach-Object { $_.Name })
        Add-Probleme $n "agregat $($e.Name) $(if ($n -eq $ETAT_CRITICAL) { 'arrete' } else { 'degrade' }) : $($mortes -join ', ')"
    }
}
if ($cartes.Count -eq 0 -and $problemes.Count -eq 0) { Stop-Inconnu 'aucune carte reseau activee' }
Add-Mesure 'cartes' $cartes.Count
Add-Mesure 'agregats' $equipes.Count
Write-Conclusion "$($detail -join ', ')$(if ($equipes.Count) { " ; $($equipes.Count) agregat(s) complet(s)" })"
