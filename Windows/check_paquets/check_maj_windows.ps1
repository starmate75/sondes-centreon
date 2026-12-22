#Requires -Version 3.0
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# NOM         : check_maj_windows.ps1
# DESCRIPTION : Vérifie l'état des mises à jour Windows : redémarrage en
#               attente (CBS, Windows Update, renommages de fichiers), date
#               de la dernière installation réussie, et en option nombre de
#               mises à jour applicables (recherche Windows Update/WSUS)
# USAGE       : check_maj_windows.ps1 [-Warning <jours>] [-Critical <jours>]
#               [-Recherche] [-WarningMaj <n>] [-CriticalSecurite <n>]
#               [-AvecRenommages]
# AUTEUR      : Développé avec amour par Romain Joire
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# La recherche des mises à jour applicables (API Microsoft.Update.Session)
# prend de 20 secondes à plusieurs minutes et interroge WSUS ou Microsoft :
# elle dépasse le délai NRPE et charge le serveur de mises à jour à chaque
# contrôle. Par défaut la sonde ne lit donc que des informations locales et
# immédiates :
#   - redémarrage en attente (clés CBS RebootPending et Windows Update
#     RebootRequired) → WARNING : les correctifs sont installés mais pas
#     actifs tant que la machine n'a pas redémarré ;
#   - âge de la dernière installation réussie → WARNING / CRITICAL au-delà
#     de 35 / 60 jours : un poste ou serveur qui ne s'est pas mis à jour
#     depuis plus d'un Patch Tuesday a une chaîne de mise à jour cassée
#     (WSUS injoignable, GPO, service désactivé).
# -Recherche ajoute le comptage des mises à jour applicables, à réserver à
# un contrôle espacé (quelques heures).
# PendingFileRenameOperations (-AvecRenommages) est ignoré par défaut : de
# nombreux installeurs l'alimentent sans qu'un redémarrage soit requis.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut, local et instantané :
#   .\check_maj_windows.ps1
#
#   Recherche des mises à jour applicables, CRITICAL dès une mise à jour de sécurité :
#   .\check_maj_windows.ps1 -Recherche -CriticalSecurite 1
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_maj_windows = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_maj_windows.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 30 -2 -u -P 8192 -c check_maj_windows
# =============================================================================

param(
    [int]$Warning          = 35,
    [int]$Critical         = 60,
    [switch]$Recherche,
    [int]$WarningMaj       = 1,
    [int]$CriticalSecurite = 0,
    [switch]$AvecRenommages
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

# ── Redemarrage en attente ─────────────────────────────────────────────────
$causes = @()
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $causes += 'CBS' }
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $causes += 'Windows Update' }
if ($AvecRenommages) {
    $renommages = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
    if ($renommages -and $renommages.PendingFileRenameOperations) { $causes += 'renommages de fichiers' }
}
$redemarrage = [int]($causes.Count -gt 0)
if ($redemarrage -eq 1) { Add-Probleme $ETAT_WARNING ('redemarrage en attente ({0})' -f ($causes -join ', ')) }

# ── Derniere installation reussie ──────────────────────────────────────────
$age = -1
try {
    $resultats = (New-Object -ComObject Microsoft.Update.AutoUpdate).Results
    $derniere = $resultats.LastInstallationSuccessDate
    if ($derniere -and ([datetime]$derniere).Year -gt 2000) {
        # La date COM est en UTC
        $age = [int]((Get-Date).ToUniversalTime() - [datetime]$derniere).TotalDays
        $detail += ('Derniere installation reussie : {0:dd/MM/yyyy HH:mm} UTC' -f [datetime]$derniere)
    }
} catch {
    $detail += ('Date de derniere installation illisible : {0}' -f $_.Exception.Message)
}
if ($age -lt 0) {
    # Repli : correctif le plus recent du journal Win32_QuickFixEngineering
    $correctif = Get-CimInstance -ClassName Win32_QuickFixEngineering -ErrorAction SilentlyContinue |
        Where-Object { $_.InstalledOn } | Sort-Object -Property InstalledOn -Descending | Select-Object -First 1
    if ($correctif) {
        $age = [int]((Get-Date) - [datetime]$correctif.InstalledOn).TotalDays
        $detail += ('Dernier correctif : {0} le {1:dd/MM/yyyy}' -f $correctif.HotFixID, [datetime]$correctif.InstalledOn)
    }
}
if ($age -lt 0) {
    Add-Probleme $ETAT_INCONNU 'date de derniere mise a jour introuvable'
} elseif ($age -ge $Critical) {
    Add-Probleme $ETAT_CRITICAL "aucune mise a jour installee depuis $age jours"
} elseif ($age -ge $Warning) {
    Add-Probleme $ETAT_WARNING "aucune mise a jour installee depuis $age jours"
}

$perfdata = "'redemarrage_attente'=$redemarrage;1;;0;1 'age_derniere_maj'=${age}d;$Warning;$Critical;0"

# ── Recherche des mises a jour applicables (optionnelle, lente) ────────────
if ($Recherche) {
    try {
        $session = New-Object -ComObject Microsoft.Update.Session
        $chercheur = $session.CreateUpdateSearcher()
        $trouvees = $chercheur.Search("IsInstalled=0 and IsHidden=0 and Type='Software'").Updates
        $nbMaj = $trouvees.Count
        $nbSecurite = 0
        for ($i = 0; $i -lt $trouvees.Count; $i++) {
            $maj = $trouvees.Item($i)
            if ($maj.MsrcSeverity) { $nbSecurite++ }
            if ($detail.Count -lt 15) { $detail += ('A installer : {0}' -f $maj.Title) }
        }
        $perfdata += " 'maj_applicables'=$nbMaj;$WarningMaj;;0 'maj_securite'=$nbSecurite;;$CriticalSecurite;0"
        if ($CriticalSecurite -gt 0 -and $nbSecurite -ge $CriticalSecurite) {
            Add-Probleme $ETAT_CRITICAL "$nbSecurite mise(s) a jour de securite a installer"
        } elseif ($WarningMaj -gt 0 -and $nbMaj -ge $WarningMaj) {
            Add-Probleme $ETAT_WARNING "$nbMaj mise(s) a jour a installer dont $nbSecurite de securite"
        }
    } catch {
        Add-Probleme $ETAT_INCONNU ('recherche Windows Update en echec : {0}' -f $_.Exception.Message)
    }
}

if ($code -ne $ETAT_OK) {
    $etiquette = @{ 1 = 'WARNING'; 2 = 'CRITICAL'; 3 = 'UNKNOWN' }[$code]
    Write-Sortie -Code $code -Ligne ('{0} - Mises a jour Windows : {1}' -f $etiquette, ($problemes -join ' / ')) -Perfdata $perfdata -Detail $detail
}
Write-Sortie -Code $ETAT_OK -Ligne "OK - Mises a jour Windows : derniere installation il y a $age jour(s), aucun redemarrage en attente" -Perfdata $perfdata -Detail $detail
