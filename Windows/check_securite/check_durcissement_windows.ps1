#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_durcissement_windows.ps1
# Description : Contrôle les réglages de sécurité essentiels d'un serveur
#               Windows : SMBv1, TLS ancien, bureau à distance, LLMNR,
#               signature SMB, protection de LSASS et UAC
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_durcissement_windows.ps1 [-Ignorer <liste>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Neuf réglages, choisis parce qu'ils servent vraiment aux attaquants : SMBv1
# (WannaCry), LLMNR et la signature SMB absente (vol d'empreintes sur le réseau
# local), WDigest (mots de passe en clair en mémoire), le spouleur d'impression
# sur un contrôleur de domaine (PrintNightmare). Ce n'est pas un audit complet,
# c'est la liste à ne pas laisser passer.
#
# Droits : administrateur (compte SYSTEM du service NSClient++ ou de l'agent)
#
# Contrôles :
#   - SMBv1 accepté par le serveur, WDigest activé, bureau à distance sans
#     authentification préalable (NLA), UAC désactivé → CRITICAL
#   - signature SMB non exigée, TLS 1.0 ou 1.1 activé explicitement, LLMNR
#     actif, LSASS non protégé → WARNING
#   - spouleur d'impression actif sur un contrôleur de domaine → WARNING
#
# Paramètres :
#   -Ignorer : Points à ignorer, séparés par des virgules : smb1, signature,
#       tls, nla, llmnr, lsass, uac, wdigest, spouleur
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_durcissement_windows.ps1
#
#   Serveur ancien, écarts connus et acceptés :
#   .\check_durcissement_windows.ps1 -Ignorer tls,llmnr
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_durcissement_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_durcissement_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_durcissement_windows
# =============================================================================

param(
    [string[]]$Ignorer = @()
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
$prefixe = 'Durcissement'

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
$Ignorer = @($Ignorer | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

# Lit une valeur de registre, ou rend la valeur par defaut de Windows
function Read-Registre {
    param([string]$Chemin, [string]$Nom, $Defaut)
    $cle = Get-Item -Path $Chemin -ErrorAction SilentlyContinue
    if ($cle -and $cle.GetValueNames() -contains $Nom) { return $cle.GetValue($Nom) }
    return $Defaut
}
$sains = 0; $controles = 0
function Test-Point {
    param([string]$Nom, [bool]$Conforme, [int]$Niveau, [string]$Texte)
    if ($Ignorer -contains $Nom) { return }
    $script:controles++
    if ($Conforme) { $script:sains++ } else { Add-Probleme $Niveau $Texte }
}
$lsa = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'; $rdp = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$smb = Get-SmbServerConfiguration
Test-Point 'smb1' (-not $smb.EnableSMB1Protocol) $ETAT_CRITICAL 'SMBv1 accepte par le serveur'
Test-Point 'signature' ([bool]$smb.RequireSecuritySignature) $ETAT_WARNING 'signature SMB non exigee'
$anciens = @()
foreach ($v in 'SSL 2.0', 'SSL 3.0', 'TLS 1.0', 'TLS 1.1') {
    if ([int64](Read-Registre "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\$v\Server" 'Enabled' 0) -ne 0) { $anciens += $v }
}
Test-Point 'tls' ($anciens.Count -eq 0) $ETAT_WARNING "protocoles anciens actives : $($anciens -join ', ')"
if ([int](Read-Registre $rdp 'fDenyTSConnections' 1) -eq 0) {
    Test-Point 'nla' ([int](Read-Registre "$rdp\WinStations\RDP-Tcp" 'UserAuthentication' 1) -eq 1) $ETAT_CRITICAL 'bureau a distance sans authentification prealable (NLA)'
}
Test-Point 'llmnr' ([int](Read-Registre 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' 'EnableMulticast' 1) -eq 0) $ETAT_WARNING 'LLMNR actif, empreintes de mots de passe exposees'
Test-Point 'wdigest' ([int](Read-Registre 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\WDigest' 'UseLogonCredential' 0) -eq 0) $ETAT_CRITICAL 'WDigest garde les mots de passe en clair en memoire'
Test-Point 'lsass' ([int](Read-Registre $lsa 'RunAsPPL' 0) -ge 1) $ETAT_WARNING 'LSASS non protege (RunAsPPL)'
Test-Point 'uac' ([int](Read-Registre 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'EnableLUA' 1) -eq 1) $ETAT_CRITICAL 'controle de compte (UAC) desactive'
if ((Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole -ge 4) {
    Test-Point 'spouleur' ("$(Get-Service -Name Spooler -ErrorAction SilentlyContinue | ForEach-Object { $_.Status })" -ne 'Running') $ETAT_WARNING 'spouleur d impression actif sur un controleur de domaine'
}
Add-Mesure 'points_controles' $controles
Add-Mesure 'points_conformes' $sains
Write-Conclusion "$sains point(s) conformes sur $controles"
