#!/usr/bin/env bash
# =============================================================================
# NOM         : check_centreon_engine.sh
# DESCRIPTION : Vérifie centengine (moteur de supervision) et ses performances
# USAGE       : check_centreon_engine.sh [-w <warn_latency>] [-c <crit_latency>]
#               [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# MODIF 1.1   : latence + totaux lus via `centenginestats` (le parsing du log ne
#               fonctionne plus en 25.10 : plus de ligne "latency" dans centengine.log,
#               et les hôtes sont dans hosts.cfg, pas hosts/*.cfg). Alerte sur la
#               latence moyenne des checks de services actifs.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_centreon_engine.sh
#
#   Avec seuils de latence personnalisés :
#   ./check_centreon_engine.sh -w 10 -c 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_centreon_engine.sh -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_centreon_engine]=/usr/lib/nagios/plugins/check_centreon_engine.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_centreon_engine -a $_SERVICEWARNING$ $_SERVICECRITICAL$
#
# =============================================================================
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"
readonly VERSION="1.3"
readonly CENGINESTATS="/usr/sbin/centenginestats"

WARN=5
CRIT=30
TIMEOUT=10

usage() {
    echo "Usage: ${PROGNAME} [-w <warn_latency_s>] [-c <crit_latency_s>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -w  Seuil WARNING latence moyenne services actifs en secondes (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL latence moyenne services actifs en secondes (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "w:c:t:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# Le service centengine doit être actif
if ! command -v systemctl &>/dev/null; then
    echo "UNKNOWN - systemctl non disponible"
    exit $UNKNOWN
fi

statut_engine=$(timeout "${TIMEOUT}" systemctl is-active centengine 2>/dev/null) || statut_engine="inconnu"
if [[ "${statut_engine}" != "active" ]]; then
    echo "CRITICAL - Service centengine arrêté (statut: ${statut_engine}) | 'latency_svc'=0s;${WARN};${CRIT};0; 'latency_host'=0s 'hosts'=0 'services'=0"
    exit $CRITICAL
fi

# Récupération des statistiques moteur (source fiable en 25.10)
if [[ ! -x "${CENGINESTATS}" ]]; then
    echo "UNKNOWN - ${CENGINESTATS} introuvable ou non exécutable"
    exit $UNKNOWN
fi

stats=$(timeout "${TIMEOUT}" "${CENGINESTATS}" 2>/dev/null) || stats=""
if [[ -z "${stats}" ]]; then
    echo "UNKNOWN - Impossible de récupérer les statistiques via centenginestats"
    exit $UNKNOWN
fi

# Latence moyenne = 3e valeur des lignes "min / max / avg"
latence_svc=$(echo "${stats}" | grep "Active Service Latency" | grep -oE '[0-9]+\.[0-9]+' | sed -n '3p')
latence_host=$(echo "${stats}" | grep "Active Host Latency" | grep -oE '[0-9]+\.[0-9]+' | sed -n '3p')
total_svc=$(echo "${stats}" | grep "Total Services" | grep -oE '[0-9]+' | head -1)
total_hosts=$(echo "${stats}" | grep "Total Hosts" | grep -oE '[0-9]+' | head -1)

# Valeurs par défaut si extraction impossible
if [[ -z "${latence_svc}" || -z "${total_svc}" ]]; then
    echo "UNKNOWN - Latence des services absente de la sortie de centenginestats"
    exit $UNKNOWN
fi
latence_host=${latence_host:-0}
total_hosts=${total_hosts:-0}

perfdata="'latency_svc'=${latence_svc}s;${WARN};${CRIT};0; 'latency_host'=${latence_host}s 'hosts'=${total_hosts} 'services'=${total_svc}"

# Comparaison en flottant (awk) sur la latence des services actifs
niveau=$(awk -v l="${latence_svc}" -v w="${WARN}" -v c="${CRIT}" 'BEGIN{ if (l>=c) print "CRIT"; else if (l>=w) print "WARN"; else print "OK" }')

case "${niveau}" in
    CRIT)
        echo "CRITICAL - centengine actif, latence services élevée : ${latence_svc}s (host ${latence_host}s) | ${perfdata}"
        exit $CRITICAL
        ;;
    WARN)
        echo "WARNING - centengine actif, latence services : ${latence_svc}s (host ${latence_host}s) | ${perfdata}"
        exit $WARNING
        ;;
    *)
        echo "OK - centengine actif, latence services ${latence_svc}s / host ${latence_host}s, ${total_hosts} hôtes, ${total_svc} services | ${perfdata}"
        exit $OK
        ;;
esac
