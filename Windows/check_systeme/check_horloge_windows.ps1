#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_horloge_windows.ps1
# Description : Mesure le décalage d'horloge d'un serveur Windows avec une
#               source de temps, et vérifie que le service de temps se
#               synchronise vraiment
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_horloge_windows.ps1 [-Serveur <texte>] [-Warning <n>]
#               [-Critical <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Au-delà de cinq minutes d'écart, Kerberos refuse tout : plus personne n'ouvre
# de session. Sur une machine virtuelle ou un contrôleur de domaine mal réglé,
# Windows prend l'heure de sa propre horloge et se déclare synchronisé.
#
# La sonde fait elle-même la requête NTP, sans dépendre de w32tm, dont la
# sortie change avec la langue.
#
# Contrôles :
#   - service W32Time arrêté → WARNING sur un membre du domaine
#   - source égale à l'horloge locale → WARNING
#   - décalage ≥ -Warning / -Critical secondes (défaut 1 / 60)
#   - serveur de temps muet → UNKNOWN
#
# Paramètres :
#   -Serveur : Serveur NTP de comparaison (défaut : la source configurée)
#   -Warning : Décalage avant WARNING, en secondes (défaut 1)
#   -Critical : Décalage avant CRITICAL, en secondes (défaut 60)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_horloge_windows.ps1
#
#   Comparer à un serveur précis :
#   .\check_horloge_windows.ps1 -Serveur ntp.exemple.lan -Warning 0.5
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_horloge_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_horloge_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_horloge_windows
# =============================================================================

param(
    [string]$Serveur = '',
    [double]$Warning = 1,
    [double]$Critical = 60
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
$prefixe = 'Horloge'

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

$service = Get-Service -Name W32Time
$domaine = (Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain
if ($service.Status -ne 'Running' -and $domaine) { Add-Probleme $ETAT_WARNING 'service W32Time arrete' }
$source = ''
if ($service.Status -eq 'Running') { $source = "$(& "$env:SystemRoot\System32\w32tm.exe" /query /source 2>&1 | Select-Object -First 1)".Trim() }
$locale = $source -match 'Local CMOS|Free-running|CMOS'
if ($locale) { Add-Probleme $ETAT_WARNING 'aucune source de temps : le serveur suit sa propre horloge' }
$cible = $Serveur
if (-not $cible -and $source -and -not $locale -and $source -notmatch '0x8007|VM IC') { $cible = ($source -split ',')[0].Trim() }
if (-not $cible) {
    $liste = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters')
    if ($liste.PSObject.Properties['NtpServer']) { $cible = (($liste.NtpServer -split '\s+')[0] -split ',')[0] }
}
if (-not $cible) { Stop-Inconnu 'aucun serveur de temps configure, en donner un avec -Serveur' }
# Requete SNTP (RFC 4330) ; la moins longue de trois mesures est la plus juste
$epoque = New-Object DateTime 1900, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)
function ConvertFrom-Ntp {
    param([byte[]]$Octets, [int]$Debut)
    $entier = [double]0; $fraction = [double]0
    for ($i = 0; $i -lt 4; $i++) { $entier = $entier * 256 + $Octets[$Debut + $i]; $fraction = $fraction * 256 + $Octets[$Debut + 4 + $i] }
    return $epoque.AddTicks([long](($entier + $fraction / 4294967296) * 10000000))
}
$ecart = $null; $meilleur = [double]::MaxValue; $strate = 0; $erreur = 'aucune reponse'
for ($n = 0; $n -lt 3; $n++) {
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.Client.ReceiveTimeout = 3000; $udp.Connect($cible, 123)
        $demande = New-Object byte[] 48; $demande[0] = 0x23
        $depart = [DateTime]::UtcNow; $chrono = [Diagnostics.Stopwatch]::StartNew()
        [void]$udp.Send($demande, 48)
        $distant = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
        $reponse = $udp.Receive([ref]$distant); $arrivee = $depart.AddTicks($chrono.Elapsed.Ticks)
        $recu = ConvertFrom-Ntp $reponse 32; $renvoi = ConvertFrom-Ntp $reponse 40
        $trajet = ($arrivee - $depart).TotalSeconds - ($renvoi - $recu).TotalSeconds
        if ($reponse[1] -gt 0 -and $reponse[1] -lt 16 -and $trajet -lt $meilleur) { $meilleur = $trajet; $strate = $reponse[1]; $ecart = (($recu - $depart).TotalSeconds + ($renvoi - $arrivee).TotalSeconds) / 2 }
    } catch { $erreur = $_.Exception.InnerException; if ($erreur) { $erreur = $erreur.Message } else { $erreur = $_.Exception.Message } } finally { $udp.Close() }
}
if ($null -eq $ecart) { Stop-Inconnu "serveur de temps $cible muet ($erreur)" }
$absolu = [math]::Round([math]::Abs($ecart), 3)
Compare-Seuil $absolu $Warning $Critical "horloge decalee de $([math]::Round($ecart, 3)) s par rapport a $cible"
Add-Mesure 'decalage' $absolu 's' $Warning $Critical
Write-Conclusion "decalage de $absolu s avec $cible (strate $strate)$(if ($source) { ", source $source" })"
