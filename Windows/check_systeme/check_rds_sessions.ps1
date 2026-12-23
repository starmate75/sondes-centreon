#Requires -Version 5.1
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rds_sessions.ps1
# Description : Compte les sessions d'un serveur de bureau à distance (RDS) et
#               repère celles qui sont déconnectées depuis longtemps
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : .\check_rds_sessions.ps1 [-Warning <n>] [-Critical <n>]
#               [-Deconnectees <n>] [-Heures <n>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Fermer la fenêtre n'est pas se déconnecter. Une session abandonnée garde ses
# programmes ouverts, ses verrous sur les fichiers et sa part de mémoire, des
# semaines durant. Sur un serveur sans rôle RDS, deux sessions oubliées
# suffisent à interdire l'entrée à l'administrateur.
#
# Droits : administrateur, pour voir les sessions des autres
#
# Contrôles :
#   - sessions actives et déconnectées ≥ -Warning / -Critical (défaut : aucun)
#   - sessions déconnectées ≥ -Deconnectees (défaut 10) → WARNING
#   - session déconnectée depuis plus de -Heures heures (défaut 72) → WARNING,
#     avec le compte
#   - serveur refusant les nouvelles connexions (maintenance) → WARNING
#
# Paramètres :
#   -Warning : Sessions ouvertes avant WARNING (défaut : aucun)
#   -Critical : Sessions ouvertes avant CRITICAL (défaut : aucun)
#   -Deconnectees : Sessions déconnectées avant WARNING (défaut 10)
#   -Heures : Durée d'une déconnexion avant WARNING, en heures (défaut 72)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   .\check_rds_sessions.ps1
#
#   Serveur de 40 utilisateurs :
#   .\check_rds_sessions.ps1 -Warning 40 -Critical 50 -Heures 24
#
#   --- Intégration NSClient++ (nsclient.ini) ---
#   [/settings/external scripts/scripts]
#   check_rds_sessions = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\NSClient++\scripts\check_rds_sessions.ps1"
#
#   --- Commande Centreon ---
#   $USER1$/check_centreon_nrpe3 -H $HOSTADDRESS$ -p 5666 -t 55 -2 -u -P 8192 -c check_rds_sessions
# =============================================================================

param(
    [double]$Warning = -1,
    [double]$Critical = -1,
    [double]$Deconnectees = 10,
    [double]$Heures = 72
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
$prefixe = 'Sessions RDS'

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

# Met une durée en secondes sous forme lisible
function Format-Duree {
    param([double]$Secondes)
    if ($Secondes -ge 172800) { return "$([math]::Floor($Secondes / 86400)) j" }
    if ($Secondes -ge 7200) { return "$([math]::Floor($Secondes / 3600)) h" }
    if ($Secondes -ge 120) { return "$([math]::Floor($Secondes / 60)) min" }
    return "$([math]::Round($Secondes)) s"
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

# L'interface WTS donne les sessions sans depender de la langue, contrairement a « quser »
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
public class SessionsWts {
    [StructLayout(LayoutKind.Sequential)] struct Info { public int Id; public IntPtr Station; public int Etat; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Detail {
        public int Etat; public int Id; public int N1; public int N2; public int N3; public int N4; public int N5; public int N6;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Station;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 17)] public string Domaine;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 21)] public string Compte;
        public long Connexion; public long Deconnexion; public long Saisie; public long Ouverture; public long Maintenant; }
    [DllImport("wtsapi32.dll", SetLastError = true)] static extern bool WTSEnumerateSessions(IntPtr h, int r, int v, out IntPtr p, out int n);
    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool WTSQuerySessionInformationW(IntPtr h, int id, int c, out IntPtr p, out int n);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
    public static List<object[]> Lire() {
        var l = new List<object[]>(); IntPtr p; int n;
        if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out p, out n)) throw new Exception("WTSEnumerateSessions : erreur " + Marshal.GetLastWin32Error());
        int t = Marshal.SizeOf(typeof(Info));
        for (int i = 0; i < n; i++) {
            var s = (Info)Marshal.PtrToStructure(new IntPtr(p.ToInt64() + i * t), typeof(Info)); IntPtr q; int m;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, s.Id, 24, out q, out m)) continue;
            var d = (Detail)Marshal.PtrToStructure(q, typeof(Detail)); WTSFreeMemory(q);
            if (!string.IsNullOrEmpty(d.Compte)) l.Add(new object[] { s.Id, s.Etat, d.Compte, d.Deconnexion, d.Maintenant });
        }
        WTSFreeMemory(p); return l;
    }
}
'@
$actives = 0; $fermees = 0; $oubliees = @()
foreach ($s in [SessionsWts]::Lire()) {
    if ($s[1] -eq 0) { $actives++; continue }
    if ($s[1] -ne 4) { continue }
    $fermees++; $h = 0
    if ($s[3] -gt 0) { $h = ($s[4] - $s[3]) / 36000000000 }
    if ($h -ge $Heures) { $oubliees += "$($s[2]) depuis $(Format-Duree ($h * 3600))" }
}
$total = $actives + $fermees
Compare-Seuil $total $Warning $Critical "$total sessions ouvertes"
Compare-Seuil $fermees $Deconnectees -1 "$fermees sessions deconnectees"
if ($oubliees.Count -gt 0) { Add-Probleme $ETAT_WARNING "$($oubliees.Count) session(s) oubliee(s) : $(($oubliees | Select-Object -First 5) -join ', ')" }
$reglage = Get-CimInstance -Namespace 'root\cimv2\TerminalServices' -ClassName Win32_TerminalServiceSetting -ErrorAction SilentlyContinue
if ($reglage -and $reglage.AllowTSConnections -eq 1 -and $reglage.SessionBrokerDrainMode -ne 0) { Add-Probleme $ETAT_WARNING 'nouvelles connexions refusees (mode maintenance)' }
Add-Mesure 'sessions' $total '' $Warning $Critical
Add-Mesure 'sessions_actives' $actives
Add-Mesure 'sessions_deconnectees' $fermees '' $Deconnectees
Write-Conclusion "$actives session(s) active(s), $fermees deconnectee(s)"
