#!/usr/bin/env bash
# =============================================================================
# NOM         : check_taille_repertoire.sh
# DESCRIPTION : Surveille la taille d'un répertoire en MB, avec évolution optionnelle
# USAGE       : check_taille_repertoire.sh -d <repertoire> [-w <warn_mb>] [-c <crit_mb>]
#               [-e] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification basique :
#   ./check_taille_repertoire.sh -d /var/log
#
#   Avec seuils en MB :
#   ./check_taille_repertoire.sh -d /var/log -w 5120 -c 10240
#
#   Avec affichage de l'évolution :
#   ./check_taille_repertoire.sh -d /var/backup -w 51200 -c 102400 -e
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_taille_repertoire.sh -d $_SERVICEPATH$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_taille_repertoire]=/usr/lib/nagios/plugins/check_taille_repertoire.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_taille_repertoire -a $_SERVICEPATH$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_taille_repertoire : /usr/lib/nagios/plugins/check_taille_repertoire.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_taille_repertoire!$_SERVICEPATH$!$_SERVICEWARNING$!$_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.2"
readonly CACHE_DIR="/var/cache/centreon"

WARN=10240
CRIT=20480
TIMEOUT=30
REPERTOIRE=""
EVOLUTION=false

usage() {
    echo "Usage: ${PROGNAME} -d <repertoire> [-w <warn_mb>] [-c <crit_mb>] [-e] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -d  Répertoire à surveiller"
    echo "  -w  Seuil WARNING taille en MB (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL taille en MB (défaut: ${CRIT})"
    echo "  -e  Calculer et afficher l'évolution (delta vs mesure précédente)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "d:w:c:et:h" opt; do
    case "${opt}" in
        d) REPERTOIRE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        e) EVOLUTION=true ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ -z "${REPERTOIRE}" ]]; then
    echo "UNKNOWN - Répertoire manquant (-d)"
    exit $UNKNOWN
fi

if [[ ! -d "${REPERTOIRE}" ]]; then
    echo "UNKNOWN - Répertoire inexistant : ${REPERTOIRE}"
    exit $UNKNOWN
fi

# Calcul de la taille (en octets via du -sb, plus précis)
sortie_du=$(LC_ALL=C timeout "${TIMEOUT}" du -sb "${REPERTOIRE}" 2>&1)
if [[ $? -eq 124 ]]; then
    echo "UNKNOWN - Calcul de la taille de ${REPERTOIRE} interrompu après ${TIMEOUT}s (-t)"
    exit $UNKNOWN
fi
taille_octets=$(awk -F'\t' '$1 ~ /^[0-9]+$/ { t = $1 } END { print t }' <<< "${sortie_du}")
if [[ -z "${taille_octets}" ]]; then
    echo "UNKNOWN - Impossible de calculer la taille de ${REPERTOIRE} ($(head -1 <<< "${sortie_du}" | cut -c1-120))"
    exit $UNKNOWN
fi
nb_illisibles=$(grep -ci 'permission denied' <<< "${sortie_du}")
taille_mb=$(( ${taille_octets:-0} / 1024 / 1024 ))

delta_mb=0
perfdata_evolution=""

# Calcul de l'évolution si demandé
if [[ "${EVOLUTION}" == true ]]; then
    if [[ ! -d "${CACHE_DIR}" ]]; then
        mkdir -p "${CACHE_DIR}" 2>/dev/null || {
            echo "UNKNOWN - Impossible de créer ${CACHE_DIR}"
            echo "UNKNOWN - Exécuter : sudo mkdir -p ${CACHE_DIR} && sudo chown centreon:centreon ${CACHE_DIR}"
            exit "${UNKNOWN}"
        }
    fi

    if [[ ! -w "${CACHE_DIR}" ]]; then
        echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture pour l'utilisateur courant"
        echo "UNKNOWN - Exécuter : sudo chown $(whoami):$(whoami) ${CACHE_DIR}"
        exit "${UNKNOWN}"
    fi

    # Hash du chemin pour nommer le fichier cache
    hash_rep=$(echo "${REPERTOIRE}" | md5sum | cut -d' ' -f1)
    fichier_cache="${CACHE_DIR}/dirsize_${hash_rep}.cache"

    if [[ -f "${fichier_cache}" ]]; then
        taille_precedente=$(cat "${fichier_cache}" 2>/dev/null) || taille_precedente=0
        delta_mb=$(( taille_mb - ${taille_precedente:-0} ))
    fi

    echo "${taille_mb}" > "${fichier_cache}" || true
    perfdata_evolution=" 'delta_mb'=${delta_mb}"
fi

perfdata="'taille_mb'=${taille_mb};${WARN};${CRIT};0;${perfdata_evolution}"

if (( taille_mb >= CRIT )); then
    echo "CRITICAL - Répertoire ${REPERTOIRE} : ${taille_mb}MB (delta: ${delta_mb}MB) | ${perfdata}"
    exit $CRITICAL
elif (( taille_mb >= WARN )); then
    echo "WARNING - Répertoire ${REPERTOIRE} : ${taille_mb}MB (delta: ${delta_mb}MB) | ${perfdata}"
    exit $WARNING
fi
if (( nb_illisibles > 0 )); then
    echo "UNKNOWN - Répertoire ${REPERTOIRE} : au moins ${taille_mb}MB, ${nb_illisibles} sous-répertoire(s) illisible(s) par $(id -un) | ${perfdata}"
    exit $UNKNOWN
fi

echo "OK - Répertoire ${REPERTOIRE} : ${taille_mb}MB (delta: ${delta_mb}MB) | ${perfdata}"
exit $OK
