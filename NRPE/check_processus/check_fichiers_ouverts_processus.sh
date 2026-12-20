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
# VERSION     : 1.2
# DATE        : 2026-05-19
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES D'UTILISATION :
#
#   Surveillance système globale (sans argument) :
#   ./check_fichiers_ouverts_processus.sh -w 80 -c 90
#
#   Surveillance par nom de processus (FDs cumulés si plusieurs instances) :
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
    echo "                Si plusieurs instances : FDs cumulés de toutes les instances"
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

    # Récupère tous les PIDs correspondant au nom exact
    liste_pids=$(pgrep -x "${nom_process}" 2>/dev/null) || true

    if [[ -z "${liste_pids}" ]]; then
        echo "UNKNOWN - Processus '${nom_process}' introuvable (aucune instance en cours d'exécution)"
        exit $UNKNOWN
    fi

    nb_instances=$(echo "${liste_pids}" | wc -l)

    # Somme des FDs ouverts pour toutes les instances
    fd_open=0
    fd_max=0
    pid_principal=""

    while IFS= read -r p; do
        [[ -z "${p}" ]] && continue
        [[ ! -d "/proc/${p}" ]] && continue

        # PID principal = le plus récent (dernier de la liste pgrep)
        pid_principal="${p}"

        # Compte les FDs de cette instance
        fds=$(timeout "${TIMEOUT}" ls -1 "/proc/${p}/fd/" 2>/dev/null | wc -l) || true
        fd_open=$(( fd_open + ${fds:-0} ))

        # Récupère la limite max de cette instance (on prend la première valeur valide)
        if [[ "${fd_max}" -eq 0 ]]; then
            limite=$(awk '/Max open files/ {print $4; exit}' "/proc/${p}/limits" 2>/dev/null) || true
            if [[ "${limite}" == "unlimited" || -z "${limite}" ]]; then
                limite=$(cat /proc/sys/fs/file-max 2>/dev/null || echo "1048576")
            fi
            fd_max="${limite:-1048576}"
        fi
    done <<< "${liste_pids}"

    # Ajuste la limite max pour plusieurs instances (cumul théorique)
    if [[ "${nb_instances}" -gt 1 ]]; then
        fd_max=$(( fd_max * nb_instances ))
        contexte="processus '${nom_process}' (${nb_instances} instances)"
    else
        contexte="processus '${nom_process}' (PID ${pid_principal})"
    fi

    if [[ "${fd_max}" -eq 0 ]]; then
        echo "UNKNOWN - Impossible de déterminer la limite de FDs pour '${nom_process}'"
        exit $UNKNOWN
    fi

    ratio=$(( fd_open * 100 / fd_max ))
    perfdata="'fd_usage_pct'=${ratio}%;${WARN};${CRIT} 'fd_open'=${fd_open} 'fd_max'=${fd_max}"

elif [[ -n "${pid}" ]]; then
    if [[ ! -d "/proc/${pid}" ]]; then
        echo "CRITICAL - Processus PID ${pid} introuvable dans /proc"
        exit $CRITICAL
    fi

    nom_process=$(cat "/proc/${pid}/comm" 2>/dev/null || echo "inconnu")
    fd_open=$(timeout "${TIMEOUT}" ls -1 "/proc/${pid}/fd/" 2>/dev/null | wc -l) || true
    fd_open=${fd_open:-0}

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
