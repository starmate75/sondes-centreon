#!/usr/bin/env bash
# =============================================================================
# NOM         : check_ports_ouverts.sh
# DESCRIPTION : Vérifie les ports en écoute et les compare à une liste blanche
# USAGE       : check_ports_ouverts.sh -a <ports_autorises_csv> [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec liste blanche de ports :
#   ./check_ports_ouverts.sh -a '22,80,443'
#
#   Serveur web avec MySQL :
#   ./check_ports_ouverts.sh -a '22,80,443,3306'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_ports_ouverts.sh -a $_SERVICEALLOWEDPORTS$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_ports_ouverts]=/usr/lib/nagios/plugins/check_ports_ouverts.sh -a $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_ports_ouverts -a $_SERVICEALLOWEDPORTS$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_ports_ouverts : /usr/lib/nagios/plugins/check_ports_ouverts.sh -a $ARG1$
#   Commande Centreon :
#   check_ports_ouverts!$_SERVICEALLOWEDPORTS$$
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
PORTS_AUTORISES=""

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") -a <ports_autorises_csv> [-t <timeout>]"
    echo "  -a  Liste des ports autorisés en CSV (ex: '22,80,443,3306') [obligatoire]"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo ""
    echo "Exemple: $(basename "$0") -a '22,80,443'"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "a:t:h" opt; do
    case "${opt}" in
        a) PORTS_AUTORISES="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification de l'option obligatoire
if [[ -z "${PORTS_AUTORISES}" ]]; then
    echo "UNKNOWN - L'option -a (liste des ports autorisés) est obligatoire"
    exit "${UNKNOWN}"
fi

# Détermination de la commande disponible pour lister les ports
CMD_PORTS=""
if command -v ss &>/dev/null; then
    CMD_PORTS="ss"
elif command -v netstat &>/dev/null; then
    CMD_PORTS="netstat"
else
    echo "UNKNOWN - Ni 'ss' ni 'netstat' ne sont disponibles"
    exit "${UNKNOWN}"
fi

# Récupération des ports en écoute (TCP uniquement, IPv4 et IPv6)
if [[ "${CMD_PORTS}" == "ss" ]]; then
    ports_en_ecoute=$(timeout "${TIMEOUT}" ss -tlnp 2>/dev/null \
        | awk 'NR>1 {print $4}' \
        | grep -oE '[0-9]+$' \
        | sort -un || true)
else
    ports_en_ecoute=$(timeout "${TIMEOUT}" netstat -tlnp 2>/dev/null \
        | awk 'NR>2 {print $4}' \
        | grep -oE '[0-9]+$' \
        | sort -un || true)
fi

if [[ -z "${ports_en_ecoute}" ]]; then
    echo "UNKNOWN - Impossible de récupérer la liste des ports en écoute"
    exit "${UNKNOWN}"
fi

# Construction de la liste des ports autorisés (tableau)
declare -A ports_autorises_map
IFS=',' read -ra liste_autorises <<< "${PORTS_AUTORISES}"
for port in "${liste_autorises[@]}"; do
    port=$(echo "${port}" | tr -d '[:space:]')
    if [[ "${port}" =~ ^[0-9]+$ ]]; then
        ports_autorises_map["${port}"]=1
    fi
done

# Comparaison : détection des ports non autorisés
ports_non_autorises=()
nb_ports_ouverts=0

while IFS= read -r port; do
    [[ -z "${port}" ]] && continue
    nb_ports_ouverts=$(( nb_ports_ouverts + 1 ))
    if [[ -z "${ports_autorises_map[${port}]+x}" ]]; then
        ports_non_autorises+=("${port}")
    fi
done <<< "${ports_en_ecoute}"

nb_non_autorises=${#ports_non_autorises[@]}
perfdata="'ports_ouverts'=${nb_ports_ouverts} 'ports_non_autorises'=${nb_non_autorises}"

# Évaluation du résultat
if [[ "${nb_non_autorises}" -gt 0 ]]; then
    liste_ko=$(IFS=','; echo "${ports_non_autorises[*]}")
    echo "CRITICAL - ${nb_non_autorises} port(s) non autorisé(s) détecté(s) : ${liste_ko} (${nb_ports_ouverts} ports ouverts au total) | ${perfdata}"
    exit "${CRITICAL}"
else
    echo "OK - Tous les ports en écoute sont autorisés (${nb_ports_ouverts} ports ouverts) | ${perfdata}"
    exit "${OK}"
fi
