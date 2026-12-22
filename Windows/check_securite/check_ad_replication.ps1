#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_ad_replication.ps1
# DESCRIPTION : Vérifie la santé d'un contrôleur de domaine Active Directory :
#               réplication entrante avec chaque partenaire (échecs
#               consécutifs, âge du dernier succès), réplication DFSR du
#               SYSVOL, partages SYSVOL/NETLOGON, services du DC et
#               joignabilité des détenteurs des rôles FSMO
# USAGE       : check_ad_replication.ps1 [-WarningMinutes <n>]
#               [-CriticalMinutes <n>] [-WarningEchecs <n>]
#               [-CriticalEchecs <n>] [-SansFsmo]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# À exécuter SUR le contrôleur de domaine (module ActiveDirectory des outils
# RSAT, présent d'office sur un DC). Les données viennent des cmdlets
# Get-ADReplicationPartnerMetadata et de WMI, indépendants de la langue du
# système : repadmin /showrepl /csv a ses en-têtes et ses messages traduits.
#
# Une réplication AD cassée ne se voit pas tout de suite : chaque DC continue
# d'authentifier avec sa propre copie. Les mots de passe changés, comptes
# désactivés et GPO modifiées divergent d'un DC à l'autre, puis au-delà de la
# durée de vie des objets supprimés (tombstone, 180 jours) le DC devient
# irrécupérable et doit être rétrogradé de force. Seuils par défaut :
#   - dernier succès de réplication plus vieux que 240 / 1440 minutes
#     (WARNING / CRITICAL) : la réplication inter-sites par défaut passe
#     toutes les 180 minutes ;
#   - échecs consécutifs avec un partenaire : 1 / 5 (WARNING / CRITICAL).
# SYSVOL en DFSR dans un état autre que « Normal » (4) → CRITICAL : les GPO
# et scripts d'ouverture de session ne sont plus diffusés. Les états 0 à 3
# (initialisation, synchronisation initiale) passent en WARNING.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_ad_replication.ps1
#
#   Site unique, réplication attendue toutes les 15 minutes :
#   .\check_ad_replication.ps1 -WarningMinutes 60 -CriticalMinutes 180
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_ad_replication = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_ad_replication.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 60 -2 -u -P 8192 -c check_ad_replication
# =============================================================================

param(
    [int]$WarningMinutes  = 240,
    [int]$CriticalMinutes = 1440,
    [int]$WarningEchecs   = 1,
    [int]$CriticalEchecs  = 5,
    [switch]$SansFsmo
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

$code = $ETAT_OK
$problemes = @()
$detail = @()
# Eleve le code courant au niveau donne et memorise le probleme
function Add-Probleme {
    param([int]$Niveau, [string]$Texte)
    if ($Niveau -gt $script:code) { $script:code = $Niveau }
    $script:problemes += $Texte
}

try {
    Import-Module ActiveDirectory -ErrorAction Stop
} catch {
    Write-Sortie -Code $ETAT_INCONNU -Ligne 'UNKNOWN - Module ActiveDirectory absent (sonde a executer sur un controleur de domaine)'
}

# ── Services du controleur de domaine ──────────────────────────────────────
foreach ($nom in @('NTDS', 'Netlogon', 'Kdc', 'DFSR', 'W32Time', 'DNS')) {
    $s = Get-Service -Name $nom -ErrorAction SilentlyContinue
    if ($nom -eq 'DNS' -and -not $s) { continue }
    if (-not $s -or $s.Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL "service $nom arrete" }
}

# ── Replication entrante par partenaire ────────────────────────────────────
$maintenant = Get-Date
$ageMax = 0
$echecsMax = 0
$nbPartenaires = 0
try {
    $metadonnees = @(Get-ADReplicationPartnerMetadata -Target $env:COMPUTERNAME -Scope Server -PartnerType Inbound -ErrorAction Stop)
} catch {
    Write-Sortie -Code $ETAT_CRITICAL -Ligne ("CRITICAL - Lecture des metadonnees de replication impossible : {0}" -f $_.Exception.Message)
}
foreach ($m in $metadonnees) {
    $nbPartenaires++
    $partenaire = ($m.Partner -replace '^CN=NTDS Settings,CN=([^,]+),.*$', '$1')
    $partition = ($m.Partition -replace '^((DC|CN)=[^,]+).*$', '$1')
    $age = -1
    if ($m.LastReplicationSuccess) { $age = [int]($maintenant - $m.LastReplicationSuccess).TotalMinutes }
    if ($age -gt $ageMax) { $ageMax = $age }
    $echecs = [int]$m.ConsecutiveReplicationFailures
    if ($echecs -gt $echecsMax) { $echecsMax = $echecs }
    $ligne = '{0} / {1} : dernier succes il y a {2} min, {3} echec(s), resultat {4}' -f $partenaire, $partition, $age, $echecs, $m.LastReplicationResult
    if ($echecs -ge $CriticalEchecs -or $age -ge $CriticalMinutes -or $age -lt 0) {
        Add-Probleme $ETAT_CRITICAL "$partenaire ($partition) : $echecs echec(s), dernier succes il y a $age min"
        $detail += $ligne
    } elseif ($echecs -ge $WarningEchecs -or $age -ge $WarningMinutes) {
        Add-Probleme $ETAT_WARNING "$partenaire ($partition) : $echecs echec(s), dernier succes il y a $age min"
        $detail += $ligne
    }
}
if ($nbPartenaires -eq 0) { $detail += 'Aucun partenaire de replication entrante (DC unique du domaine)' }

# ── SYSVOL ─────────────────────────────────────────────────────────────────
foreach ($partage in @('SYSVOL', 'NETLOGON')) {
    if (-not (Get-CimInstance -ClassName Win32_Share -Filter "Name='$partage'" -ErrorAction SilentlyContinue)) {
        Add-Probleme $ETAT_CRITICAL "partage $partage absent"
    }
}
$etatSysvol = $null
$dossier = Get-CimInstance -Namespace 'root\MicrosoftDFS' -ClassName DfsrReplicatedFolderInfo -ErrorAction SilentlyContinue |
    Where-Object { $_.ReplicatedFolderName -eq 'SYSVOL Share' } | Select-Object -First 1
if ($dossier) {
    $etatSysvol = [int]$dossier.State
    $libelles = @{ 0 = 'non initialise'; 1 = 'initialise'; 2 = 'synchronisation initiale'; 3 = 'recuperation automatique'; 4 = 'normal'; 5 = 'en erreur' }
    if ($etatSysvol -eq 5) {
        Add-Probleme $ETAT_CRITICAL 'replication DFSR du SYSVOL en erreur'
    } elseif ($etatSysvol -ne 4) {
        Add-Probleme $ETAT_WARNING ('SYSVOL DFSR en etat {0}' -f $libelles[$etatSysvol])
    }
} else {
    $detail += 'SYSVOL non replique par DFSR (FRS, ou DFSR illisible)'
}

# ── Roles FSMO ─────────────────────────────────────────────────────────────
if (-not $SansFsmo) {
    try {
        $domaine = Get-ADDomain -ErrorAction Stop
        $foret = Get-ADForest -ErrorAction Stop
        $roles = @{
            'PDC'                = $domaine.PDCEmulator
            'RID'                = $domaine.RIDMaster
            'Infrastructure'     = $domaine.InfrastructureMaster
            'Schema'             = $foret.SchemaMaster
            'Attribution de noms' = $foret.DomainNamingMaster
        }
        foreach ($role in $roles.Keys) {
            $hote = $roles[$role]
            $client = New-Object System.Net.Sockets.TcpClient
            $tentative = $client.BeginConnect($hote, 389, $null, $null)
            $joint = $tentative.AsyncWaitHandle.WaitOne(3000, $false) -and $client.Connected
            $client.Close()
            if (-not $joint) { Add-Probleme $ETAT_CRITICAL "maitre $role ($hote) injoignable" }
            $detail += "FSMO $role : $hote"
        }
    } catch {
        Add-Probleme $ETAT_WARNING ('roles FSMO illisibles : {0}' -f $_.Exception.Message)
    }
}

$perfdata = "'partenaires'=$nbPartenaires;;;0 'echecs_consecutifs_max'=$echecsMax;$WarningEchecs;$CriticalEchecs;0 'age_replication_max'=${ageMax}min;$WarningMinutes;$CriticalMinutes;0"
if ($null -ne $etatSysvol) { $perfdata += " 'etat_sysvol'=$etatSysvol;;;0;5" }

if ($code -ne $ETAT_OK) {
    $etiquette = @{ 1 = 'WARNING'; 2 = 'CRITICAL' }[$code]
    Write-Sortie -Code $code -Ligne ('{0} - AD {1} : {2}' -f $etiquette, $env:COMPUTERNAME, ($problemes -join ' / ')) -Perfdata $perfdata -Detail $detail
}
Write-Sortie -Code $ETAT_OK -Ligne "OK - AD $($env:COMPUTERNAME) : replication saine avec $nbPartenaires partenaire(s)/partition(s), SYSVOL normal, roles FSMO joignables" -Perfdata $perfdata -Detail $detail
