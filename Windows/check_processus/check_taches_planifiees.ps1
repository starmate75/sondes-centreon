#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_taches_planifiees.ps1
# DESCRIPTION : Détecte les tâches planifiées Windows en échec (dernier code
#               de résultat non nul) ou qui ont manqué des exécutions, hors
#               tâches système de Microsoft, avec filtrage par dossier et
#               par nom
# USAGE       : check_taches_planifiees.ps1 [-Dossier <chemin>]
#               [-Exclure <regex>] [-AvecMicrosoft] [-Critical]
#               [-ManqueesWarning <n>]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# Une tâche planifiée qui échoue ne laisse aucune trace visible : pas de
# fenêtre, pas d'alerte, juste un code dans la colonne « Résultat de la
# dernière exécution » que personne ne regarde. Les sauvegardes, exports et
# purges maison en sont les premières victimes.
#
# Codes de résultat qui ne sont PAS des échecs :
#   0x0        succès
#   0x41301    tâche en cours d'exécution
#   0x41303    jamais exécutée (tâche neuve ou planifiée plus tard)
#   0x41325    exécution mise en file d'attente
#   0x41306    arrêtée par l'utilisateur
#   0x800710E0 refusée par une condition (secteur, inactivité) : non lancée
# Les tâches désactivées sont ignorées. Les tâches de \Microsoft\ le sont
# aussi par défaut : beaucoup échouent par conception (télémétrie, tâches
# de maintenance sans objet sur un serveur), -AvecMicrosoft les inclut.
# WARNING par défaut, CRITICAL avec -Critical.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les tâches hors Microsoft :
#   .\check_taches_planifiees.ps1
#
#   Seulement les tâches d'exploitation rangées dans \Exploitation\, en CRITICAL :
#   .\check_taches_planifiees.ps1 -Dossier '\Exploitation\' -Critical
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_taches = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_taches_planifiees.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_taches
# =============================================================================

param(
    [string]$Dossier       = '\',
    [string]$Exclure       = '',
    [switch]$AvecMicrosoft,
    [switch]$Critical,
    [int]$ManqueesWarning  = 1
)

Set-StrictMode -Version 2.0
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ETAT_OK       = 0
$ETAT_WARNING  = 1
$ETAT_CRITICAL = 2
$ETAT_INCONNU  = 3

# Codes de resultat qui ne sont pas des echecs (cf. en-tete)
# En UInt32 comme LastTaskResult : 0x800710E0 ne tient pas dans un Int32
$CODES_NORMAUX = [uint32[]]@(0, 267009, 267011, 267045, 267014, 2147946720)

# Ecrit la sortie au format Nagios puis termine avec le code correspondant
function Write-Sortie {
    param([int]$Code, [string]$Ligne, [string]$Perfdata = '', [string[]]$Detail = @())

    $sortie = $Ligne
    if ($Perfdata -ne '') { $sortie = "$Ligne | $Perfdata" }
    Write-Output $sortie
    foreach ($d in $Detail) { Write-Output $d }
    exit $Code
}

try {
    $taches = @(Get-ScheduledTask -TaskPath "$($Dossier.TrimEnd('\'))\*" -ErrorAction Stop | Where-Object { $_.State -ne 'Disabled' })
} catch {
    Write-Sortie -Code $ETAT_INCONNU -Ligne ("UNKNOWN - Lecture des taches planifiees impossible : {0}" -f $_.Exception.Message)
}
if (-not $AvecMicrosoft) { $taches = @($taches | Where-Object { $_.TaskPath -notlike '\Microsoft\*' }) }
if ($Exclure -ne '') { $taches = @($taches | Where-Object { ($_.TaskPath + $_.TaskName) -notmatch $Exclure }) }

$enEchec = @()
$manquees = @()
foreach ($t in $taches) {
    $info = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
    if (-not $info) { continue }
    $nom = $t.TaskPath + $t.TaskName
    if ($CODES_NORMAUX -notcontains [uint32]$info.LastTaskResult) {
        $enEchec += ('{0} : code 0x{1:X} le {2:dd/MM HH:mm}' -f $nom, $info.LastTaskResult, $info.LastRunTime)
    }
    if ($ManqueesWarning -gt 0 -and $info.NumberOfMissedRuns -ge $ManqueesWarning) {
        $manquees += ('{0} : {1} execution(s) manquee(s)' -f $nom, $info.NumberOfMissedRuns)
    }
}

$niveau = $ETAT_WARNING
$etiquette = 'WARNING'
if ($Critical) { $niveau = $ETAT_CRITICAL; $etiquette = 'CRITICAL' }

$perfdata = "'taches_en_echec'=$($enEchec.Count);1;;0 'taches_manquees'=$($manquees.Count);$ManqueesWarning;;0 'taches'=$($taches.Count);;;0"
$detail = @($enEchec) + @($manquees)

if ($enEchec.Count -gt 0) {
    $noms = ($enEchec | ForEach-Object { ($_ -split ' : ')[0] }) -join ', '
    Write-Sortie -Code $niveau -Ligne "$etiquette - $($enEchec.Count) tache(s) planifiee(s) en echec : $noms" -Perfdata $perfdata -Detail $detail
}
if ($manquees.Count -gt 0) {
    Write-Sortie -Code $ETAT_WARNING -Ligne "WARNING - $($manquees.Count) tache(s) planifiee(s) avec executions manquees" -Perfdata $perfdata -Detail $detail
}
Write-Sortie -Code $ETAT_OK -Ligne "OK - $($taches.Count) tache(s) planifiee(s) active(s), aucune en echec" -Perfdata $perfdata
