#!/usr/bin/env bash
# =============================================================================
# NOM         : check_age_fichiers.sh
# DESCRIPTION : Détecte les fichiers stagnants (orphelins, non traités) dans un répertoire
# USAGE       : check_age_fichiers.sh -d <repertoire> [-p <pattern>] [-w <warn_h>]
#               [-c <crit_h>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Détection de fichiers stagnants dans un répertoire :
#   ./check_age_fichiers.sh -d /var/spool/import
#
#   Avec filtre et seuils personnalisés :
#   ./check_age_fichiers.sh -d /tmp -p '*.tmp' -w 12 -c 48
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_age_fichiers.sh -d $_SERVICEPATH$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_age_fichiers]=/usr/lib/nagios/plugins/check_age_fichiers.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_age_fichiers -a $_SERVICEPATH$ $_SERVICEWARNING$ $_SERVICECRITICAL$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_age_fichiers : /usr/lib/nagios/plugins/check_age_fichiers.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_age_fichiers!$_SERVICEPATH$!$_SERVICEWARNING$!$_SERVICECRITICAL$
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

WARN=24
CRIT=72
REPERTOIRE=""
PATTERN="*"

usage() {
    echo "Usage: ${PROGNAME} -d <repertoire> [-p <pattern>] [-w <warn_heures>] [-c <crit_heures>] [-h]"
    echo ""
    echo "Options:"
    echo "  -d  Répertoire à surveiller"
    echo "  -p  Pattern de fichiers (défaut: *, ex: '*.log', '*.tmp')"
    echo "  -w  Seuil WARNING âge fichier en heures (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL âge fichier en heures (défaut: ${CRIT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "d:p:w:c:h" opt; do
    case "${opt}" in
        d) REPERTOIRE="${OPTARG}" ;;
        p) PATTERN="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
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
if [[ ! -r "${REPERTOIRE}" || ! -x "${REPERTOIRE}" ]]; then
    echo "UNKNOWN - Répertoire illisible par $(id -un) : ${REPERTOIRE}"
    exit $UNKNOWN
fi

ts_now=$(date +%s)

fichiers_vieux_warn=0
fichiers_vieux_crit=0
age_max_h=0
fichier_plus_vieux=""

# Analyse de tous les fichiers correspondant au pattern
while IFS= read -r -d '' fichier; do
    # Timestamp de dernière modification
    ts_modif=$(stat -c '%Y' "${fichier}" 2>/dev/null) || continue
    age_s=$(( ts_now - ts_modif ))
    age_h=$(( age_s / 3600 ))

    if (( age_h > age_max_h )); then
        age_max_h=${age_h}
        fichier_plus_vieux="${fichier}"
    fi

    if (( age_h >= CRIT )); then
        (( fichiers_vieux_crit++ )) || true
    elif (( age_h >= WARN )); then
        (( fichiers_vieux_warn++ )) || true
    fi
done < <(find "${REPERTOIRE}" -maxdepth 1 -name "${PATTERN}" -type f -print0 2>/dev/null)

fichiers_vieux=$(( fichiers_vieux_warn + fichiers_vieux_crit ))
perfdata="'fichiers_vieux'=${fichiers_vieux};1;1 'fichier_plus_vieux_h'=${age_max_h};${WARN};${CRIT};0;"

if (( fichiers_vieux_crit > 0 )); then
    nom_vieux=$(basename "${fichier_plus_vieux}")
    echo "CRITICAL - ${fichiers_vieux_crit} fichier(s) vieux de plus de ${CRIT}h dans ${REPERTOIRE} (le plus vieux: ${nom_vieux}, ${age_max_h}h) | ${perfdata}"
    exit $CRITICAL
elif (( fichiers_vieux_warn > 0 )); then
    nom_vieux=$(basename "${fichier_plus_vieux}")
    echo "WARNING - ${fichiers_vieux_warn} fichier(s) vieux de plus de ${WARN}h dans ${REPERTOIRE} (le plus vieux: ${nom_vieux}, ${age_max_h}h) | ${perfdata}"
    exit $WARNING
fi

echo "OK - Aucun fichier stagnant dans ${REPERTOIRE} (pattern: ${PATTERN}, seuils: +${WARN}h warn, +${CRIT}h crit) | ${perfdata}"
exit $OK
