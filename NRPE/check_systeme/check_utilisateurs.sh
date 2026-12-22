#!/usr/bin/env bash
# =============================================================================
# NOM         : check_utilisateurs.sh
# DESCRIPTION : Surveille les sessions utilisateurs connectées au système
# USAGE       : check_utilisateurs.sh [-u <user>] [-m <max_sessions>] [-r] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# DATE        : 2026-12-22
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# OPTIONS     :
#   -u <user>         Alerte (WARNING) si cet utilisateur spécifique est connecté
#                     (option réservée aux utilisateurs non-root, root géré séparément)
#   -m <max>          Seuil CRITICAL sur le nombre total de sessions
#   -r                Autoriser root connecté (désactive l'alerte root)
#   -t <timeout>      Timeout en secondes (défaut: 10)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des sessions connectées (alerte root par défaut) :
#   ./check_utilisateurs.sh
#
#   Autoriser root, limiter les sessions :
#   ./check_utilisateurs.sh -r -m 10
#
#   Alerte si un utilisateur spécifique est connecté :
#   ./check_utilisateurs.sh -u deployer
#
#   Alerte si déployer connecté ET limite de sessions :
#   ./check_utilisateurs.sh -u deployer -m 5
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_utilisateurs.sh -m $_SERVICEMAXSESSIONS$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_utilisateurs]=/usr/lib/nagios/plugins/check_utilisateurs.sh -m $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_utilisateurs -a $_SERVICEMAXSESSIONS$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_utilisateurs : /usr/lib/nagios/plugins/check_utilisateurs.sh -m $ARG1$
#   Commande Centreon :
#   check_utilisateurs!$_SERVICEMAXSESSIONS$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
utilisateur_surveille=""
max_sessions=""
autoriser_root=0

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-u <user>] [-m <max_sessions>] [-r] [-t <timeout>]"
    echo "  -u  Alerte (WARNING) si l'utilisateur spécifié est connecté (non-root)"
    echo "  -m  Seuil maximum de sessions (CRITICAL si dépassé)"
    echo "  -r  Autoriser root connecté sans alerte"
    echo "  -t  Timeout en secondes (défaut: 10)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "u:m:rt:h" opt; do
    case "${opt}" in
        u) utilisateur_surveille="${OPTARG}" ;;
        m) max_sessions="${OPTARG}" ;;
        r) autoriser_root=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Validation ---
if [[ -n "${max_sessions}" ]] && ! [[ "${max_sessions}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Le nombre maximum de sessions doit être un entier positif"
    exit "${UNKNOWN}"
fi

# --- Vérification des prérequis ---
if ! command -v who &>/dev/null; then
    echo "UNKNOWN - Commande 'who' introuvable"
    exit "${UNKNOWN}"
fi

# --- Récupération des sessions actives ---
sortie_who=$(timeout "${TIMEOUT}" who 2>/dev/null)
code_retour=$?

if [[ "${code_retour}" -eq 124 ]]; then
    echo "UNKNOWN - Timeout dépassé lors de l'exécution de 'who'"
    exit "${UNKNOWN}"
fi

# Comptage du nombre total de sessions
nb_sessions=0
if [[ -n "${sortie_who}" ]]; then
    nb_sessions=$(echo "${sortie_who}" | grep -c '.' || true)
fi

# Liste des utilisateurs connectés (uniques)
utilisateurs_connectes=$(echo "${sortie_who}" | awk '{print $1}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)

# --- Détection root multi-source ---
root_detecte=0

# Source 1 : who
if echo "${sortie_who}" | awk '{print $1}' | grep -q '^root$' 2>/dev/null; then
    root_detecte=1
fi

# Source 2 : w (détecte les sessions su -)
if [[ "${root_detecte}" -eq 0 ]] && command -v w &>/dev/null; then
    if timeout "${TIMEOUT}" w -h 2>/dev/null | awk '{print $1}' | grep -q '^root$'; then
        root_detecte=1
    fi
fi

# Source 3 : loginctl (sessions systemd)
if [[ "${root_detecte}" -eq 0 ]] && command -v loginctl &>/dev/null; then
    if timeout "${TIMEOUT}" loginctl list-sessions 2>/dev/null | grep -q '\broot\b'; then
        root_detecte=1
    fi
fi

# Déterminer le TTY de root pour le message (via who)
root_tty=""
if [[ "${root_detecte}" -eq 1 ]]; then
    root_tty=$(echo "${sortie_who}" | awk '$1=="root" {print $2}' | head -1)
fi

# --- Initialisation des variables de résultat ---
etat="${OK}"
messages=()

# --- Vérification : root connecté ---
if [[ "${root_detecte}" -eq 1 ]]; then
    if [[ "${autoriser_root}" -eq 0 ]]; then
        if [[ -n "${root_tty}" ]]; then
            messages+=("Alerte : session root active (tty: ${root_tty})")
        else
            messages+=("Alerte : session root active (détectée via loginctl ou w)")
        fi
        etat="${CRITICAL}"
    else
        # Root autorisé : mentionner dans le message final si besoin
        messages+=("root connecté (autorisé)")
    fi
fi

# --- Vérification : utilisateur spécifique surveillé (non-root) ---
if [[ -n "${utilisateur_surveille}" && "${utilisateur_surveille}" != "root" ]]; then
    if echo "${sortie_who}" | awk '{print $1}' | grep -q "^${utilisateur_surveille}$"; then
        nb_sessions_user=$(echo "${sortie_who}" | awk '{print $1}' | grep -c "^${utilisateur_surveille}$" || true)
        messages+=("utilisateur '${utilisateur_surveille}' connecté (${nb_sessions_user} session(s))")
        if [[ "${etat}" -lt "${WARNING}" ]]; then
            etat="${WARNING}"
        fi
    fi
fi

# --- Vérification : nombre maximum de sessions ---
if [[ -n "${max_sessions}" ]]; then
    if [[ "${nb_sessions}" -gt "${max_sessions}" ]]; then
        messages+=("${nb_sessions} sessions actives (seuil : ${max_sessions})")
        if [[ "${etat}" -lt "${CRITICAL}" ]]; then
            etat="${CRITICAL}"
        fi
    fi
fi

# --- Perfdata ---
warn_perf="${max_sessions:-}"
perfdata="'sessions'=${nb_sessions};${warn_perf};;0;"

# --- Construction du message de sortie ---
if [[ "${#messages[@]}" -eq 0 ]]; then
    if [[ "${nb_sessions}" -eq 0 ]]; then
        msg_principal="Aucune session active"
    else
        msg_principal="${nb_sessions} session(s) active(s) : ${utilisateurs_connectes}"
    fi
elif [[ "${etat}" -eq "${OK}" ]]; then
    # Seul cas OK avec message : root autorisé
    msg_root="${messages[0]}"
    if [[ "${nb_sessions}" -eq 0 ]]; then
        msg_principal="Aucune autre session — ${msg_root}"
    else
        msg_principal="${nb_sessions} session(s) active(s) (${utilisateurs_connectes}) — ${msg_root}"
    fi
else
    msg_principal=$(printf '%s, ' "${messages[@]}" | sed 's/, $//')
    msg_principal="${msg_principal} — ${nb_sessions} session(s) au total"
    if [[ -n "${utilisateurs_connectes}" ]]; then
        msg_principal="${msg_principal} (${utilisateurs_connectes})"
    fi
fi

# --- Sortie selon l'état ---
case "${etat}" in
    "${OK}")       echo "OK - ${msg_principal} | ${perfdata}"; exit "${OK}" ;;
    "${WARNING}")  echo "WARNING - ${msg_principal} | ${perfdata}"; exit "${WARNING}" ;;
    "${CRITICAL}") echo "CRITICAL - ${msg_principal} | ${perfdata}"; exit "${CRITICAL}" ;;
    *)             echo "UNKNOWN - État indéterminé | ${perfdata}"; exit "${UNKNOWN}" ;;
esac
