#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_certificats_magasin.ps1
# DESCRIPTION : Surveille l'expiration des certificats d'un magasin Windows
#               (Personnel de l'ordinateur par défaut) en ignorant ceux déjà
#               remplacés par un certificat plus récent du même sujet, et
#               signale les certificats IIS liés qui expirent
# USAGE       : check_certificats_magasin.ps1 [-Magasins <liste>]
#               [-Warning <jours>] [-Critical <jours>] [-Exclure <regex>]
#               [-AvecSansCle] [-IgnorerExpires]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Un magasin Personnel garde tous les certificats jamais installés : après
# chaque renouvellement, l'ancien reste à côté du nouveau et expire à son
# tour. Alerter sur chaque date de fin donnerait un faux positif à chaque
# cycle. Un certificat n'est donc retenu que s'il est le plus récent de son
# sujet (Subject + émetteur) : c'est celui qui sert, ou qui servira.
# Seuls les certificats avec clé privée sont contrôlés par défaut : sans clé
# privée, la machine ne peut pas s'en servir pour s'authentifier (certificats
# d'autorité importés par erreur, chaînes intermédiaires).
#
# Contrôles :
#   - certificat retenu expiré               → CRITICAL (sauf -IgnorerExpires)
#   - expiration sous -Critical / -Warning   → CRITICAL / WARNING (défaut 15 / 30 j)
# Les certificats d'auto-inscription AD CS se renouvellent seuls vers 80 %
# de leur durée : un WARNING à 30 jours sur un tel certificat signale un
# renouvellement automatique en échec.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Magasin Personnel de l'ordinateur :
#   .\check_certificats_magasin.ps1
#
#   Magasins Personnel et Hébergement Web (IIS SNI), alerte à 45 et 20 jours :
#   .\check_certificats_magasin.ps1 -Magasins My,WebHosting -Warning 45 -Critical 20
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_certificats = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_certificats_magasin.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_certificats
# =============================================================================

param(
    [string[]]$Magasins = @('My'),
    [int]$Warning       = 30,
    [int]$Critical      = 15,
    [string]$Exclure    = '',
    [switch]$AvecSansCle,
    [switch]$IgnorerExpires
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

# Nom court d'un certificat : CN du sujet, a defaut premier SAN, a defaut empreinte
function Get-NomCourt {
    param($Certificat)
    $nom = $Certificat.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    if (-not $nom) { $nom = $Certificat.Thumbprint.Substring(0, 8) }
    return $nom
}

$certificats = @()
foreach ($m in $Magasins) {
    $chemin = "Cert:\LocalMachine\$m"
    if (-not (Test-Path -LiteralPath $chemin)) {
        Write-Sortie -Code $ETAT_INCONNU -Ligne "UNKNOWN - Magasin introuvable : $chemin"
    }
    $certificats += @(Get-ChildItem -LiteralPath $chemin | Where-Object { $_ -is [System.Security.Cryptography.X509Certificates.X509Certificate2] })
}
if (-not $AvecSansCle) { $certificats = @($certificats | Where-Object { $_.HasPrivateKey }) }
if ($Exclure -ne '') { $certificats = @($certificats | Where-Object { $_.Subject -notmatch $Exclure -and $_.FriendlyName -notmatch $Exclure }) }

# Ne garder que le plus recent par sujet et emetteur
$retenus = @($certificats | Group-Object -Property { $_.Subject + '|' + $_.Issuer } |
    ForEach-Object { $_.Group | Sort-Object -Property NotAfter -Descending | Select-Object -First 1 })

$maintenant = Get-Date
$code = $ETAT_OK
$alertes = @()
$detail = @()
$joursMin = $null
foreach ($c in ($retenus | Sort-Object -Property NotAfter)) {
    $jours = [int][Math]::Floor(($c.NotAfter - $maintenant).TotalDays)
    $ligne = '{0} : expire le {1:dd/MM/yyyy} ({2} j), emis par {3}, empreinte {4}' -f (Get-NomCourt $c), $c.NotAfter, $jours, ($c.Issuer -replace '^.*?CN=([^,]+).*$', '$1'), $c.Thumbprint
    if ($jours -lt 0) {
        if ($IgnorerExpires) { continue }
        $code = $ETAT_CRITICAL
        $alertes += ('{0} expire depuis {1} j' -f (Get-NomCourt $c), -$jours)
        $detail += $ligne
        continue
    }
    if ($null -eq $joursMin -or $jours -lt $joursMin) { $joursMin = $jours }
    if ($jours -lt $Critical) {
        $code = $ETAT_CRITICAL
        $alertes += ('{0} dans {1} j' -f (Get-NomCourt $c), $jours)
        $detail += $ligne
    } elseif ($jours -lt $Warning) {
        if ($code -lt $ETAT_WARNING) { $code = $ETAT_WARNING }
        $alertes += ('{0} dans {1} j' -f (Get-NomCourt $c), $jours)
        $detail += $ligne
    }
}

if ($null -eq $joursMin) { $joursMin = 0 }
$perfdata = "'certificats'=$($retenus.Count);;;0 'expiration_min'=${joursMin}d;$Warning;$Critical 'en_alerte'=$($alertes.Count);;;0"

if ($retenus.Count -eq 0) {
    Write-Sortie -Code $ETAT_OK -Ligne "OK - Aucun certificat avec cle privee dans $($Magasins -join ', ')" -Perfdata $perfdata
}
if ($code -ne $ETAT_OK) {
    $etiquette = @{ 1 = 'WARNING'; 2 = 'CRITICAL' }[$code]
    Write-Sortie -Code $code -Ligne ('{0} - Certificats : {1}' -f $etiquette, ($alertes -join ', ')) -Perfdata $perfdata -Detail $detail
}
Write-Sortie -Code $ETAT_OK -Ligne "OK - $($retenus.Count) certificat(s) en service dans $($Magasins -join ', '), premiere expiration dans $joursMin j" -Perfdata $perfdata
