#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_comptes_locaux.ps1
# Description : Contrôle les comptes locaux d'un serveur Windows :
#               administrateurs inattendus, compte invité, mots de passe sans
#               expiration ou très anciens
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_comptes_locaux.ps1 [-Attendus <liste>] [-AgeMax <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le compte de dépannage créé pour un prestataire est resté administrateur. Sur
# trente serveurs, il a le même mot de passe, vieux de six ans : un seul
# serveur tombé et les autres suivent.
#
# Le groupe est retrouvé par son identifiant de sécurité, pas par son nom, qui
# change avec la langue de Windows.
#
# Contrôles :
#   - membre du groupe Administrateurs absent de -Attendus → CRITICAL
#   - compte Invité activé → CRITICAL
#   - compte actif sans mot de passe exigé → CRITICAL
#   - mot de passe d'un compte actif plus vieux que -AgeMax jours (défaut 365)
#     → WARNING
#   - contrôleur de domaine : pas de comptes locaux → UNKNOWN
#
# Paramètres :
#   -Attendus : Membres admis du groupe Administrateurs, séparés par des
#       virgules ; caractères génériques acceptés (défaut : liste affichée, non
#       jugée)
#   -AgeMax : Âge du mot de passe d'un compte actif avant WARNING, en jours ;
#       -1 pour ne pas juger (défaut 365)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_comptes_locaux.ps1
#
#   Administrateurs admis dans le domaine :
#   .\check_comptes_locaux.ps1 -Attendus 'Administrator,EXEMPLE\Domain Admins,EXEMPLE\GRP-Serveurs-*'
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_comptes_locaux = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_comptes_locaux.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_comptes_locaux
# =============================================================================

param(
    [string[]]$Attendus = @(),
    [double]$AgeMax = 365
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
$prefixe = 'Comptes locaux'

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
$Attendus = @($Attendus | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if ((Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole -ge 4) { Stop-Inconnu 'un controleur de domaine n a pas de comptes locaux, voir check_ad_privileges.ps1' }
$groupe = Get-CimInstance -ClassName Win32_Group -Filter "LocalAccount = TRUE AND SID = 'S-1-5-32-544'"
# ADSI plutot que Get-LocalGroupMember, qui echoue des qu'un membre a ete supprime du domaine
$membres = @(([ADSI]"WinNT://$env:COMPUTERNAME/$($groupe.Name),group").psbase.Invoke('Members') | ForEach-Object {
    $chemin = $_.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $_, $null) -replace '^WinNT://', ''
    $morceaux = $chemin -split '/'
    if ($morceaux.Count -ge 2 -and $morceaux[-2] -ne $env:COMPUTERNAME) { "$($morceaux[-2])\$($morceaux[-1])" } else { $morceaux[-1] }
})
if ($Attendus.Count -gt 0) {
    foreach ($m in $membres) {
        $admis = $false
        foreach ($a in $Attendus) { if ($m -like $a) { $admis = $true } }
        if (-not $admis) { Add-Probleme $ETAT_CRITICAL "$m est administrateur sans etre attendu" }
    }
}
$actifs = 0
foreach ($c in @(Get-LocalUser | Where-Object { $_.Enabled })) {
    $actifs++
    if ("$($c.SID)" -match '-501$') { Add-Probleme $ETAT_CRITICAL "compte invite ($($c.Name)) active" }
    if (-not $c.PasswordRequired) { Add-Probleme $ETAT_CRITICAL "compte $($c.Name) actif sans mot de passe exige" }
    if ($c.PasswordLastSet) {
        $age = [math]::Floor(((Get-Date) - $c.PasswordLastSet).TotalDays)
        Compare-Seuil $age $AgeMax -1 "mot de passe de $($c.Name) vieux de $age j"
    }
}
Add-Mesure 'administrateurs' $membres.Count
Add-Mesure 'comptes_actifs' $actifs
Write-Conclusion "$($membres.Count) administrateur(s) : $($membres -join ', ') ; $actifs compte(s) local(aux) actif(s)"
