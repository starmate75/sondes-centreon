#!/usr/bin/env bash
# =============================================================================
# NOM         : check_resolution_dns.sh
# DESCRIPTION : Vérifie la résolution DNS d'un FQDN et mesure le temps de réponse
# USAGE       : check_resolution_dns.sh -H <fqdn> [-e <ip_attendue>] [-r <resolver>] [-w <warn_ms>] [-c <crit_ms>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Résolution DNS basique :
#   ./check_resolution_dns.sh -H monserveur.exemple.com
#
#   Avec vérification de l'IP et résolveur spécifique :
#   ./check_resolution_dns.sh -H monserveur.exemple.com -e 10.172.120.185 -r 8.8.8.8
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_resolution_dns.sh -H $_SERVICEFQDN$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_resolution_dns]=/usr/lib/nagios/plugins/check_resolution_dns.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_resolution_dns -a $_SERVICEFQDN$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_resolution_dns : /usr/lib/nagios/plugins/check_resolution_dns.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_resolution_dns!$_SERVICEFQDN$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Codes de retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
WARN=100
CRIT=500
fqdn=""
ip_attendue=""
resolver=""

# --- Affichage de l'aide ---
afficher_aide() {
    echo "Usage: $(basename "$0") -H <fqdn> [-e <ip_attendue>] [-r <resolver>] [-w <warn_ms>] [-c <crit_ms>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -H  FQDN à résoudre (obligatoire)"
    echo "  -e  IP attendue : CRITICAL si l'IP résolue est différente"
    echo "  -r  Résolveur DNS spécifique à utiliser (ex: 8.8.8.8)"
    echo "  -w  Seuil warning en ms  (défaut: ${WARN})"
    echo "  -c  Seuil critical en ms (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes  (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
}

# --- Lecture des arguments ---
while getopts "H:e:r:w:c:t:h" opt; do
    case "${opt}" in
        H) fqdn="${OPTARG}" ;;
        e) ip_attendue="${OPTARG}" ;;
        r) resolver="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) afficher_aide; exit ${UNKNOWN} ;;
        *) echo "UNKNOWN - Option invalide"; afficher_aide; exit ${UNKNOWN} ;;
    esac
done

# --- Vérification des paramètres obligatoires ---
if [[ -z "${fqdn}" ]]; then
    echo "UNKNOWN - FQDN manquant (-H)"
    exit ${UNKNOWN}
fi

# --- Mesure du temps de résolution ---
# date +%s%N donne les nanosecondes pour une précision milliseconde
ts_debut=$(date +%s%N)

# --- Détection de la commande disponible : dig (préféré) ou nslookup ---
if command -v dig > /dev/null 2>&1; then
    # Construction de la commande dig avec options optionnelles
    if [[ -n "${resolver}" ]]; then
        sortie_dns=$(timeout "${TIMEOUT}" dig +short +time="${TIMEOUT}" "${fqdn}" "@${resolver}" 2>&1)
    else
        sortie_dns=$(timeout "${TIMEOUT}" dig +short +time="${TIMEOUT}" "${fqdn}" 2>&1)
    fi
    code_retour=$?

    # Extraction de la première IP résolue (filtrer les CNAME, ne garder que les IPv4)
    ip_resolue=$(echo "${sortie_dns}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')

elif command -v nslookup > /dev/null 2>&1; then
    if [[ -n "${resolver}" ]]; then
        sortie_dns=$(timeout "${TIMEOUT}" nslookup "${fqdn}" "${resolver}" 2>&1)
    else
        sortie_dns=$(timeout "${TIMEOUT}" nslookup "${fqdn}" 2>&1)
    fi
    code_retour=$?

    # Extraction de l'IP depuis la sortie nslookup
    ip_resolue=$(echo "${sortie_dns}" | grep -A9 "Name:" | grep "Address:" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+')

else
    echo "UNKNOWN - Ni 'dig' ni 'nslookup' ne sont disponibles sur ce système"
    exit ${UNKNOWN}
fi

ts_fin=$(date +%s%N)

# --- Calcul du temps de résolution en millisecondes ---
duree_ms=$(( (ts_fin - ts_debut) / 1000000 ))

# --- Gestion du timeout ---
if [[ "${code_retour}" -eq 124 ]]; then
    echo "CRITICAL - Timeout (${TIMEOUT}s) lors de la résolution DNS de ${fqdn} | resolution_ms=${TIMEOUT}000;${WARN};${CRIT}"
    exit ${CRITICAL}
fi

# --- Vérification que la résolution a abouti ---
if [[ -z "${ip_resolue}" ]]; then
    echo "CRITICAL - Résolution DNS échouée pour ${fqdn} | resolution_ms=${duree_ms};${WARN};${CRIT}"
    exit ${CRITICAL}
fi

# --- Construction des perfdata ---
# Plusieurs adresses possibles, dans un ordre qui change à chaque réponse
toutes_ip="${ip_resolue}"
ip_resolue=$(paste -sd',' <<< "${toutes_ip}")

perfdata="'resolution_ms'=${duree_ms};${WARN};${CRIT}"

# --- Vérification de l'IP attendue si spécifiée ---
if [[ -n "${ip_attendue}" ]]; then
    if ! grep -qxF "${ip_attendue}" <<< "${toutes_ip}"; then
        echo "CRITICAL - ${fqdn} résolu en ${ip_resolue} mais attendu ${ip_attendue} (${duree_ms}ms) | ${perfdata}"
        exit ${CRITICAL}
    fi
fi

# --- Message de base ---
if [[ -n "${resolver}" ]]; then
    message="${fqdn} -> ${ip_resolue} via ${resolver} en ${duree_ms}ms"
else
    message="${fqdn} -> ${ip_resolue} en ${duree_ms}ms"
fi

# --- Évaluation des seuils de temps ---
if [[ "${duree_ms}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${message} | ${perfdata}"
    exit ${CRITICAL}
elif [[ "${duree_ms}" -ge "${WARN}" ]]; then
    echo "WARNING - ${message} | ${perfdata}"
    exit ${WARNING}
else
    echo "OK - ${message} | ${perfdata}"
    exit ${OK}
fi
