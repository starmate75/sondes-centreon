#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pare_feu_windows.ps1
# Description : Vérifie que le pare-feu Windows est actif sur chaque profil,
#               rejette par défaut, et qu'aucune règle n'ouvre tout à tout le
#               monde
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_pare_feu_windows.ps1 [-Profils <liste>]
#               [-Exclure <texte>] [-SansRegles]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le pare-feu coupé « cinq minutes pour un test » l'est encore des années
# après. L'autre classique est la règle qui autorise tout, tous ports et toutes
# adresses, ajoutée par un installeur ou un soir d'exaspération.
#
# Contrôles :
#   - service MpsSvc arrêté, ou profil exigé désactivé → CRITICAL
#   - profil acceptant les connexions entrantes par défaut → CRITICAL
#   - règle entrante active autorisant tout programme, tout port et toute
#     adresse → WARNING, avec son nom
#
# Paramètres :
#   -Profils : Profils exigés, séparés par des virgules (défaut : les trois)
#   -Exclure : Règles à ignorer, expression régulière sur leur nom
#   -SansRegles : Ne pas examiner les règles
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_pare_feu_windows.ps1
#
#   Serveur du domaine seulement :
#   .\check_pare_feu_windows.ps1 -Profils Domain -Exclure '^Sauvegarde'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_pare_feu_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_pare_feu_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_pare_feu_windows
# =============================================================================

param(
    [string[]]$Profils = @('Domain', 'Private', 'Public'),
    [string]$Exclure = '',
    [switch]$SansRegles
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
$prefixe = 'Pare-feu'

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
$Profils = @($Profils | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if (-not (Get-Module -ListAvailable -Name NetSecurity)) { Stop-Inconnu 'module NetSecurity absent de ce serveur' }
Import-Module NetSecurity -WarningAction SilentlyContinue

if ((Get-Service -Name MpsSvc).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service du pare-feu (MpsSvc) arrete' }
$actifs = 0
foreach ($p in Get-NetFirewallProfile -PolicyStore ActiveStore) {
    if ($Profils -notcontains "$($p.Name)") { continue }
    if ("$($p.Enabled)" -ne 'True') { Add-Probleme $ETAT_CRITICAL "profil $($p.Name) desactive"; continue }
    $actifs++
    if ("$($p.DefaultInboundAction)" -eq 'Allow') { Add-Probleme $ETAT_CRITICAL "profil $($p.Name) : tout ce qui entre est accepte par defaut" }
}
$ouvertes = @(); $nb = 0
if (-not $SansRegles) {
    $regles = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow | Where-Object { "$($_.Enabled)" -eq 'True' })
    $nb = $regles.Count
    # Une requete par regle prendrait une minute : tous les filtres sont lus d'un coup, puis rapproches
    $ports = @{}; foreach ($f in Get-NetFirewallPortFilter -PolicyStore ActiveStore) { $ports[$f.InstanceID] = $f }
    $adresses = @{}; foreach ($f in Get-NetFirewallAddressFilter -PolicyStore ActiveStore) { $adresses[$f.InstanceID] = $f }
    $programmes = @{}; foreach ($f in Get-NetFirewallApplicationFilter -PolicyStore ActiveStore) { $programmes[$f.InstanceID] = $f }
    $services = @{}; foreach ($f in Get-NetFirewallServiceFilter -PolicyStore ActiveStore) { $services[$f.InstanceID] = $f }
    foreach ($r in $regles) {
        $i = $r.InstanceID
        if (-not $ports.ContainsKey($i) -or -not $adresses.ContainsKey($i)) { continue }
        if ("$($ports[$i].Protocol)" -ne 'Any' -and "$($ports[$i].LocalPort)" -ne 'Any') { continue }
        if ("$($ports[$i].Protocol)" -notin 'Any', 'TCP', 'UDP') { continue }
        if ("$($adresses[$i].RemoteAddress)" -ne 'Any') { continue }
        if ($programmes.ContainsKey($i) -and ("$($programmes[$i].Program)" -ne 'Any' -or "$($programmes[$i].Package)" -ne '')) { continue }
        if ($services.ContainsKey($i) -and "$($services[$i].Service)" -ne 'Any') { continue }
        if ($Exclure -and $r.DisplayName -match $Exclure) { continue }
        $ouvertes += $r.DisplayName
    }
    $ouvertes = @($ouvertes | Sort-Object -Unique)
    if ($ouvertes.Count -gt 0) { Add-Probleme $ETAT_WARNING "$($ouvertes.Count) regle(s) ouvrant tout a tous : $(($ouvertes | Select-Object -First 5) -join ', ')" }
    Add-Mesure 'regles_entrantes' $nb
    Add-Mesure 'regles_trop_ouvertes' $ouvertes.Count
}
Add-Mesure 'profils_actifs' $actifs
Write-Conclusion "$actifs profil(s) actif(s), $nb regle(s) entrantes, aucune ouverte a tous"
