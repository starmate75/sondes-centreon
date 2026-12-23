#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dfsr.ps1
# Description : Contrôle la réplication de fichiers DFS (DFS-R) : état des
#               dossiers et retard avec chaque partenaire
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_dfsr.ps1 [-Warning <n>] [-Critical <n>]
#               [-Exclure <texte>] [-SansRetard]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Deux serveurs de fichiers censés être identiques, et le second a trois
# semaines de retard : on l'apprend le jour où l'on bascule dessus. Après un
# arrêt brutal, DFS-R attend parfois une commande manuelle pour repartir, et ne
# l'écrit que dans son journal.
#
# Droits : administrateur de ce serveur et des partenaires, pour mesurer le
# retard
#
# Contrôles :
#   - service DFSR arrêté → CRITICAL
#   - dossier en erreur → CRITICAL ; en synchronisation initiale ou en
#     récupération → WARNING
#   - fichiers en attente vers ou depuis un partenaire ≥ -Warning / -Critical
#     (défaut 100 / 1000)
#   - partenaire injoignable, ou son service DFSR arrêté → CRITICAL
#   - aucune connexion active → WARNING
#   - aucun dossier répliqué → UNKNOWN
#
# Paramètres :
#   -Warning : Fichiers en attente avec un partenaire avant WARNING (défaut
#       100)
#   -Critical : Fichiers en attente avec un partenaire avant CRITICAL (défaut
#       1000)
#   -Exclure : Dossiers répliqués à ignorer, expression régulière
#   -SansRetard : Ne pas mesurer le retard (partenaires injoignables depuis ce
#       serveur)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_dfsr.ps1
#
#   Gros dossiers, retard de nuit admis :
#   .\check_dfsr.ps1 -Warning 5000 -Critical 50000
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_dfsr = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_dfsr.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_dfsr
# =============================================================================

param(
    [double]$Warning = 100,
    [double]$Critical = 1000,
    [string]$Exclure = '',
    [switch]$SansRetard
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
$prefixe = 'Replication DFS'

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

$jeton = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $jeton.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Inconnu 'droits administrateur requis' }

if ((Get-Service -Name DFSR).Status -ne 'Running') { Add-Probleme $ETAT_CRITICAL 'service DFSR arrete'; Write-Conclusion '' }
$espace = 'root\MicrosoftDFS'
$dossiers = @(Get-CimInstance -Namespace $espace -ClassName DfsrReplicatedFolderInfo | Where-Object { -not $Exclure -or $_.ReplicatedFolderName -notmatch $Exclure })
if ($dossiers.Count -eq 0) { Stop-Inconnu 'aucun dossier replique sur ce serveur' }
$libelles = @{ 0 = 'non initialise'; 1 = 'initialise'; 2 = 'en synchronisation initiale'; 3 = 'en recuperation'; 4 = 'normal'; 5 = 'en erreur' }
$connexions = @(Get-CimInstance -Namespace $espace -ClassName DfsrConnectionConfig | Where-Object { $_.Enabled })
$pire = 0; $detail = ''; $lectures = 0; $muets = @()
foreach ($d in $dossiers) {
    $s = [int]$d.State
    if ($s -eq 5) { Add-Probleme $ETAT_CRITICAL "$($d.ReplicatedFolderName) en erreur"; continue }
    if ($s -ne 4) { Add-Probleme $ETAT_WARNING "$($d.ReplicatedFolderName) $($libelles[$s])"; continue }
    if ($SansRetard) { continue }
    foreach ($c in @($connexions | Where-Object { $_.ReplicationGroupGuid -eq $d.ReplicationGroupGuid })) {
        # Le vecteur de version du destinataire, soumis a la source, donne ce qui lui manque
        $partenaire = $c.PartnerName; $cle = "ReplicatedFolderGuid = '$($d.ReplicatedFolderGuid)'"
        try {
            $la = Get-WmiObject -ComputerName $partenaire -Namespace $espace -Class DfsrReplicatedFolderInfo -Filter $cle
            $ici = Get-WmiObject -Namespace $espace -Class DfsrReplicatedFolderInfo -Filter $cle
        } catch { Add-Probleme $ETAT_CRITICAL "$($d.ReplicatedFolderName) : partenaire $partenaire injoignable"; continue }
        if (-not $la) {
            if ($muets -contains "$partenaire $($d.ReplicatedFolderName)") { continue }
            $muets += "$partenaire $($d.ReplicatedFolderName)"
            # Service arrete, sa classe WMI repond encore, mais vide
            $distant = Get-WmiObject -ComputerName $partenaire -Class Win32_Service -Filter "Name = 'DFSR'" -ErrorAction SilentlyContinue
            if (-not $distant -or $distant.State -ne 'Running') { Add-Probleme $ETAT_CRITICAL "$($d.ReplicatedFolderName) : service DFSR arrete sur $partenaire" }
            else { Add-Probleme $ETAT_WARNING "$($d.ReplicatedFolderName) : dossier inconnu de $partenaire, retard non mesurable" }
            continue
        }
        if ($c.Inbound) { $source = $la; $destination = $ici; $sens = "depuis $partenaire" } else { $source = $ici; $destination = $la; $sens = "vers $partenaire" }
        $vecteur = $destination.GetVersionVector()
        $compte = $null; if ($vecteur.ReturnValue -eq 0) { $compte = $source.GetOutboundBacklogFileCount($vecteur.VersionVector) }
        if (-not $compte -or $compte.ReturnValue -ne 0) { Add-Probleme $ETAT_INCONNU "$($d.ReplicatedFolderName) : retard non mesurable $sens"; continue }
        $retard = [int64]$compte.BacklogFileCount; $lectures++
        if ($retard -gt $pire) { $pire = $retard; $detail = " ($($d.ReplicatedFolderName) $sens)" }
        Compare-Seuil $retard $Warning $Critical "$($d.ReplicatedFolderName) : $retard fichier(s) en attente $sens"
    }
}
Add-Mesure 'dossiers' $dossiers.Count
if ($SansRetard) { Write-Conclusion "$($dossiers.Count) dossier(s) replique(s) en etat normal, retard non mesure" }
if ($lectures -gt 0) { Add-Mesure 'fichiers_en_attente' $pire '' $Warning $Critical }
if ($lectures -eq 0 -and $muets.Count -eq 0 -and $problemes.Count -eq 0) { Add-Probleme $ETAT_WARNING 'aucune connexion active avec un partenaire' }
Write-Conclusion "$($dossiers.Count) dossier(s) replique(s), au plus $pire fichier(s) en attente$detail"
