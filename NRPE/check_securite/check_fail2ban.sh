#!/usr/bin/env bash
# =============================================================================
# NOM         : check_fail2ban.sh
# DESCRIPTION : Vérifie le statut de fail2ban et compte les IPs bannies
# USAGE       : check_fail2ban.sh [-j <jail>] [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification globale (toutes les jails) :
#   ./check_fail2ban.sh
#
#   Vérification d'une jail spécifique :
#   ./check_fail2ban.sh -j sshd -w 10 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_fail2ban.sh -j $_SERVICEJAIL$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_fail2ban]=/usr/lib/nagios/plugins/check_fail2ban.sh -j $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_fail2ban -a $_SERVICEJAIL$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_fail2ban : /usr/lib/nagios/plugins/check_fail2ban.sh -j $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_fail2ban!$_SERVICEJAIL$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=10
WARN=10
CRIT=50
JAIL=""

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-j <jail>] [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo "  -j  Nom de la jail spécifique à surveiller (défaut: toutes)"
    echo "  -w  Seuil warning pour le nombre d'IPs bannies (défaut: ${WARN})"
    echo "  -c  Seuil critical pour le nombre d'IPs bannies (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "j:w:c:t:h" opt; do
    case "${opt}" in
        j) JAIL="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification que fail2ban-client est disponible
if ! command -v fail2ban-client &>/dev/null; then
    echo "UNKNOWN - fail2ban-client introuvable dans le PATH"
    exit "${UNKNOWN}"
fi

# Vérification que fail2ban est en cours d'exécution
statut_service=$(timeout "${TIMEOUT}" fail2ban-client ping 2>&1)
if [[ $? -ne 0 ]] || [[ "${statut_service}" != *"pong"* ]]; then
    echo "CRITICAL - Le service fail2ban ne répond pas (arrêté ou inaccessible)"
    exit "${CRITICAL}"
fi

# Comptage des IPs bannies
total_ips=0
jails_actives=0
detail_jails=""

if [[ -n "${JAIL}" ]]; then
    # Surveillance d'une jail spécifique
    resultat=$(timeout "${TIMEOUT}" fail2ban-client status "${JAIL}" 2>&1)
    if [[ $? -ne 0 ]]; then
        echo "UNKNOWN - Impossible d'interroger la jail '${JAIL}' : ${resultat}"
        exit "${UNKNOWN}"
    fi
    # Extraction du nombre d'IPs bannies
    total_ips=$(awk 'tolower($0) ~ /currently banned/ {print $NF; exit}' <<< "${resultat}" || echo "0")
    total_ips=${total_ips:-0}
    jails_actives=1
    detail_jails="jail ${JAIL}"
else
    # Récupération de la liste de toutes les jails
    liste_jails=$(timeout "${TIMEOUT}" fail2ban-client status 2>/dev/null \
        | grep "Jail list" | sed 's/.*Jail list://;s/,//g' || true)

    if [[ -z "${liste_jails}" ]]; then
        echo "OK - fail2ban actif mais aucune jail configurée | 'ips_bannies'=0;${WARN};${CRIT} 'jails_actives'=0"
        exit "${OK}"
    fi

    # Parcours de chaque jail
    for jail in ${liste_jails}; do
        jail=$(echo "${jail}" | tr -d '[:space:]')
        [[ -z "${jail}" ]] && continue

        resultat_jail=$(timeout "${TIMEOUT}" fail2ban-client status "${jail}" 2>/dev/null || true)
        ips_jail=$(awk 'tolower($0) ~ /currently banned/ {print $NF; exit}' <<< "${resultat_jail}" || echo "0")
        ips_jail=${ips_jail:-0}

        if [[ "${ips_jail}" =~ ^[0-9]+$ ]]; then
            total_ips=$(( total_ips + ips_jail ))
            jails_actives=$(( jails_actives + 1 ))
        fi
    done
    detail_jails="${jails_actives} jails actives"
fi

# Validation du résultat
if ! [[ "${total_ips}" =~ ^[0-9]+$ ]]; then
    total_ips=0
fi

perfdata="'ips_bannies'=${total_ips};${WARN};${CRIT} 'jails_actives'=${jails_actives}"

# Évaluation des seuils
if [[ "${total_ips}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${total_ips} IPs bannies (${detail_jails}) | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${total_ips}" -ge "${WARN}" ]]; then
    echo "WARNING - ${total_ips} IPs bannies (${detail_jails}) | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - fail2ban actif, ${total_ips} IPs bannies (${detail_jails}) | ${perfdata}"
    exit "${OK}"
fi
