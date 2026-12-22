#!/usr/bin/env bash
# =============================================================================
# NOM         : check_fichiers_ouverts_processus.sh
# DESCRIPTION : Surveille le nombre de fichiers/sockets ouverts par un processus
#               ou globalement au niveau système. Un descripteur de fichier (FD)
#               représente une connexion ouverte : fichier en lecture/écriture,
#               socket réseau, pipe. Chaque processus a une limite système
#               (ulimit -n). Si un processus approche de sa limite, il commence
#               à refuser des connexions ou des ouvertures de fichiers. Cette
#               sonde détecte cette situation avant qu'elle ne devienne critique.
# USAGE       : check_fichiers_ouverts_processus.sh [-p <pid>] [-n <nom>] [-w <warn%>] [-c <crit%>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# DATE        : 2026-12-22
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES D'UTILISATION :
#
#   Surveillance système globale (sans argument) :
#   ./check_fichiers_ouverts_processus.sh -w 80 -c 90
#
#   Surveillance par nom de processus (instance la plus proche de sa limite) :
#   ./check_fichiers_ouverts_processus.sh -n nginx -w 70 -c 85
#   ./check_fichiers_ouverts_processus.sh -n php-fpm -w 80 -c 90
#
#   Surveillance par PID fixe :
#   ./check_fichiers_ouverts_processus.sh -p 1234 -w 70 -c 85
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_fichiers_ouverts_processus.sh -n $_SERVICEPROCESS$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_fichiers_ouverts_processus]=/usr/lib/nagios/plugins/check_fichiers_ouverts_processus.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_fichiers_ouverts_processus -a $_SERVICEPROCESS$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_fichiers_ouverts_processus : /usr/lib/nagios/plugins/check_fichiers_ouverts_processus.sh -n $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_fichiers_ouverts_processus!$_SERVICEPROCESS$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

WARN=80
CRIT=90
TIMEOUT=10
pid=""
nom_process=""

afficher_aide() {
    echo "Usage: $(basename "$0") [-p <pid>] [-n <nom>] [-w <warn%>] [-c <crit%>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -p <pid>      PID du processus à surveiller"
    echo "  -n <nom>      Nom du processus à surveiller (résolution automatique du PID)"
    echo "                Si plusieurs instances : la plus proche de sa limite"
    echo "  -w <warn%>    Seuil warning en pourcentage (défaut: 80)"
    echo "  -c <crit%>    Seuil critical en pourcentage (défaut: 90)"
    echo "  -t <timeout>  Délai d'expiration en secondes (défaut: 10)"
    echo "  -h            Afficher cette aide"
    echo ""
    echo "Sans -p ni -n : surveillance du niveau système global (/proc/sys/fs/file-nr)"
}

while getopts "p:n:w:c:t:h" opt; do
    case $opt in
        p) pid="$OPTARG" ;;
        n) nom_process="$OPTARG" ;;
        w) WARN="$OPTARG" ;;
        c) CRIT="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -$OPTARG"; exit $UNKNOWN ;;
    esac
done

if [[ "${WARN}" -ge "${CRIT}" ]]; then
    echo "UNKNOWN - Le seuil warning (${WARN}%) doit être inférieur au seuil critical (${CRIT}%)"
    exit $UNKNOWN
fi

# Résolution du PID depuis le nom du processus
if [[ -n "${nom_process}" ]]; then
    if ! command -v pgrep &>/dev/null; then
        echo "UNKNOWN - pgrep non disponible (paquet procps requis)"
        exit $UNKNOWN
    fi

    # Nom exact, que le noyau tronque à 15 caractères
    liste_pids=$(pgrep -x "${nom_process:0:15}" 2>/dev/null) || true

    if [[ -z "${liste_pids}" ]]; then
        echo "UNKNOWN - Processus '${nom_process}' introuvable (aucune instance en cours d'exécution)"
        exit $UNKNOWN
    fi

    nb_instances=$(echo "${liste_pids}" | wc -l)

    # Chaque instance a sa propre limite : on retient la plus proche de la sienne
    ratio=-1
    illisibles=0
    while IFS= read -r p; do
        [[ -z "${p}" || ! -d "/proc/${p}" ]] && continue
        if ! fds=$(timeout "${TIMEOUT}" ls -1 "/proc/${p}/fd/" 2>/dev/null); then
            [[ -d "/proc/${p}" ]] && illisibles=$(( illisibles + 1 ))
            continue
        fi
        nb_fds=$(grep -c . <<< "${fds}")
        limite=$(awk '/Max open files/ {print $4; exit}' "/proc/${p}/limits" 2>/dev/null)
        [[ "${limite}" =~ ^[1-9][0-9]*$ ]] || limite=$(cat /proc/sys/fs/file-max 2>/dev/null || echo "1048576")
        ratio_instance=$(( nb_fds * 100 / limite ))
        if [[ "${ratio_instance}" -gt "${ratio}" ]]; then
            ratio="${ratio_instance}"
            fd_open="${nb_fds}"
            fd_max="${limite}"
            pid_principal="${p}"
        fi
    done <<< "${liste_pids}"

    if [[ "${illisibles}" -gt 0 ]] && [[ "${ratio}" -lt "${CRIT}" ]]; then
        echo "UNKNOWN - Descripteurs de ${illisibles}/${nb_instances} instance(s) de '${nom_process}' illisibles : exécuter la sonde en root (sudo)"
        exit $UNKNOWN
    fi
    if [[ "${ratio}" -lt 0 ]]; then
        echo "UNKNOWN - Processus '${nom_process}' arrêté pendant la mesure"
        exit $UNKNOWN
    fi
    contexte="processus '${nom_process}' (PID ${pid_principal}"
    [[ "${nb_instances}" -gt 1 ]] && contexte+=", le plus chargé de ${nb_instances} instances"
    contexte+=")"
    perfdata="'fd_usage_pct'=${ratio}%;${WARN};${CRIT} 'fd_open'=${fd_open} 'fd_max'=${fd_max}"

elif [[ -n "${pid}" ]]; then
    if [[ ! -d "/proc/${pid}" ]]; then
        echo "CRITICAL - Processus PID ${pid} introuvable dans /proc"
        exit $CRITICAL
    fi

    nom_process=$(cat "/proc/${pid}/comm" 2>/dev/null || echo "inconnu")
    if ! fds=$(timeout "${TIMEOUT}" ls -1 "/proc/${pid}/fd/" 2>/dev/null); then
        echo "UNKNOWN - Descripteurs du PID ${pid} illisibles : exécuter la sonde en root (sudo)"
        exit $UNKNOWN
    fi
    fd_open=$(grep -c . <<< "${fds}")

    fd_max=$(awk '/Max open files/ {print $4; exit}' "/proc/${pid}/limits" 2>/dev/null) || true
    if [[ "${fd_max}" == "unlimited" || -z "${fd_max}" ]]; then
        fd_max=$(cat /proc/sys/fs/file-max 2>/dev/null || echo "1048576")
    fi

    if [[ "${fd_max}" -gt 0 ]]; then
        ratio=$(( fd_open * 100 / fd_max ))
    else
        echo "UNKNOWN - Impossible de déterminer la limite de FDs pour le PID ${pid}"
        exit $UNKNOWN
    fi

    perfdata="'fd_usage_pct'=${ratio}%;${WARN};${CRIT} 'fd_open'=${fd_open} 'fd_max'=${fd_max}"
    contexte="processus '${nom_process}' (PID ${pid})"

else
    # Mode surveillance système global via /proc/sys/fs/file-nr
    if [[ ! -f /proc/sys/fs/file-nr ]]; then
        echo "UNKNOWN - /proc/sys/fs/file-nr non disponible"
        exit $UNKNOWN
    fi

    file_nr=$(timeout "${TIMEOUT}" cat /proc/sys/fs/file-nr 2>/dev/null) || true

    if [[ -z "${file_nr}" ]]; then
        echo "UNKNOWN - Impossible de lire /proc/sys/fs/file-nr"
        exit $UNKNOWN
    fi

    fd_open=$(echo "${file_nr}" | awk '{print $1}')
    fd_max=$(echo "${file_nr}"  | awk '{print $3}')

    if [[ -z "${fd_open}" || -z "${fd_max}" || "${fd_max}" -eq 0 ]]; then
        echo "UNKNOWN - Valeurs invalides dans /proc/sys/fs/file-nr : '${file_nr}'"
        exit $UNKNOWN
    fi

    ratio=$(( fd_open * 100 / fd_max ))
    perfdata="'fd_usage_pct'=${ratio}%;${WARN};${CRIT} 'fd_open'=${fd_open} 'fd_max'=${fd_max}"
    contexte="système"
fi

if [[ "${ratio}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Descripteurs de fichiers ${contexte} : ${ratio}% utilisés (${fd_open}/${fd_max}) | ${perfdata}"
    exit $CRITICAL
elif [[ "${ratio}" -ge "${WARN}" ]]; then
    echo "WARNING - Descripteurs de fichiers ${contexte} : ${ratio}% utilisés (${fd_open}/${fd_max}) | ${perfdata}"
    exit $WARNING
else
    echo "OK - Descripteurs de fichiers ${contexte} : ${ratio}% utilisés (${fd_open}/${fd_max}) | ${perfdata}"
    exit $OK
fi
