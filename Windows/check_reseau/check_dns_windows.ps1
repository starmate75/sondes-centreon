#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dns_windows.ps1
# Description : Contrôle un serveur DNS Windows : zones en pause ou expirées,
#               redirecteurs muets, enregistrements du domaine et nettoyage des
#               noms périmés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_dns_windows.ps1 [-Zones <liste>] [-Nom <texte>]
#               [-Nettoyage]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le redirecteur saisi il y a dix ans était celui de l'ancien opérateur. Le
# second répond, donc tout marche, avec trois secondes de plus par nom inédit.
# Et sans nettoyage, trois machines finissent par porter la même adresse dans
# le DNS.
#
# Droits : administrateur du serveur DNS
#
# Contrôles :
#   - service DNS arrêté → CRITICAL ; zone exigée absente → CRITICAL
#   - zone en pause, expirée ou non chargée → CRITICAL
#   - redirecteur muet → WARNING, tous → CRITICAL
#   - domaine Active Directory : enregistrement _ldap._tcp.dc._msdcs absent →
#     CRITICAL
#   - avec -Nettoyage, nettoyage désactivé sur le serveur ou sur une zone
#     dynamique → WARNING
#
# Paramètres :
#   -Zones : Zones exigées, séparées par des virgules
#   -Nom : Nom à résoudre par les redirecteurs, vide pour ne pas les tester
#       (défaut example.com)
#   -Nettoyage : Exiger le nettoyage des enregistrements périmés
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_dns_windows.ps1
#
#   Deux zones, nettoyage exigé :
#   .\check_dns_windows.ps1 -Zones exemple.lan,2.0.192.in-addr.arpa -Nettoyage
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_dns_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_dns_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_dns_windows
# =============================================================================

param(
    [string[]]$Zones = @(),
    [string]$Nom = 'example.com',
    [switch]$Nettoyage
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
$prefixe = 'DNS Windows'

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
$Zones = @($Zones | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if (-not (Get-Module -ListAvailable -Name DnsServer)) { Stop-Inconnu 'module DnsServer absent de ce serveur' }
Import-Module DnsServer -WarningAction SilentlyContinue

if ((Get-Service -Name DNS).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service DNS arrete'; Write-Conclusion '' }
$liste = @(Get-DnsServerZone -WarningAction SilentlyContinue | Where-Object { -not $_.IsAutoCreated -and $_.ZoneName -ne 'TrustAnchors' })
foreach ($z in $Zones) { if (@($liste | Where-Object { $_.ZoneName -eq $z }).Count -eq 0) { Add-Probleme $ETAT_CRITICAL "zone $z absente" } }
foreach ($z in $liste) {
    if ($z.IsPaused) { Add-Probleme $ETAT_CRITICAL "zone $($z.ZoneName) en pause" }
    if ($z.PSObject.Properties['IsShutdown'] -and $z.IsShutdown) { Add-Probleme $ETAT_CRITICAL "zone $($z.ZoneName) non chargee ou expiree" }
}
$sains = 0; $redirecteurs = @((Get-DnsServerForwarder -WarningAction SilentlyContinue).IPAddress | Where-Object { $_ })
if ($Nom) {
    $muets = @()
    foreach ($r in $redirecteurs) {
        try { [void](Resolve-DnsName -Name $Nom -Server "$r" -DnsOnly -NoHostsFile -QuickTimeout -Type A); $sains++ }
        catch { if ("$($_.FullyQualifiedErrorId)" -match 'RCODE_NAME_ERROR') { $sains++ } else { $muets += "$r" } }
    }
    if ($muets.Count -gt 0) { $n = $ETAT_WARNING; if ($sains -eq 0) { $n = $ETAT_CRITICAL }; Add-Probleme $n "redirecteur(s) muet(s) : $($muets -join ', ')" }
}
$ordinateur = Get-CimInstance -ClassName Win32_ComputerSystem
if ($ordinateur.DomainRole -ge 4) {
    try { $srv = @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$($ordinateur.Domain)" -Type SRV -Server 127.0.0.1 -DnsOnly | Where-Object { "$($_.Type)" -eq 'SRV' }) } catch { $srv = @() }
    if ($srv.Count -eq 0) { Add-Probleme $ETAT_CRITICAL "aucun controleur annonce dans _msdcs.$($ordinateur.Domain), les postes ne trouvent plus le domaine" }
    Add-Mesure 'controleurs_annonces' $srv.Count
}
if ($Nettoyage) {
    if (-not (Get-DnsServerScavenging -WarningAction SilentlyContinue).ScavengingState) { Add-Probleme $ETAT_WARNING 'nettoyage des noms perimes desactive sur le serveur' }
    foreach ($z in @($liste | Where-Object { "$($_.ZoneType)" -eq 'Primary' -and "$($_.DynamicUpdate)" -ne 'None' -and $_.ZoneName -notlike '_msdcs.*' })) {
        if (-not (Get-DnsServerZoneAging -Name $z.ZoneName -WarningAction SilentlyContinue).AgingEnabled) { Add-Probleme $ETAT_WARNING "zone $($z.ZoneName) sans vieillissement des noms" }
    }
}
Add-Mesure 'zones' $liste.Count
Add-Mesure 'redirecteurs' $redirecteurs.Count
Write-Conclusion "$($liste.Count) zone(s) servies, $sains redirecteur(s) sur $($redirecteurs.Count) repondent"
