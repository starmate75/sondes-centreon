#!/usr/bin/env bash
# =============================================================================
# NOM         : check_openstack.sh
# DESCRIPTION : Surveille une infrastructure OpenStack via le CLI openstack
# USAGE       : check_openstack.sh [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# CONFIGURATION : Créer le fichier de credentials avant utilisation
#
#   sudo bash -c 'cat > /etc/centreon/openstack_credentials.conf << EOF
#   # Credentials OpenStack - créé le $(date +%Y-%m-%d)
#   export OS_AUTH_URL="http://keystone.example.com:5000/v3"
#   export OS_PROJECT_NAME="admin"
#   export OS_USERNAME="admin"
#   export OS_PASSWORD="mot_de_passe"
#   export OS_USER_DOMAIN_NAME="Default"
#   export OS_PROJECT_DOMAIN_NAME="Default"
#   export OS_IDENTITY_API_VERSION="3"
#   EOF'
#   sudo chmod 640 /etc/centreon/openstack_credentials.conf
#   sudo chown root:centreon /etc/centreon/openstack_credentials.conf
#
# VÉRIFICATION : check_openstack.sh -t 30
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'infrastructure OpenStack :
#   ./check_openstack.sh
#
#   Avec timeout personnalisé :
#   ./check_openstack.sh -t 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_openstack.sh -t $_SERVICETIMEOUT$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_openstack]=/usr/lib/nagios/plugins/check_openstack.sh -t $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_openstack -a $_SERVICETIMEOUT$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_openstack : /usr/lib/nagios/plugins/check_openstack.sh -t $ARG1$
#   Commande Centreon :
#   check_openstack!$_SERVICETIMEOUT$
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
readonly CREDENTIALS_FILE="/etc/centreon/openstack_credentials.conf"

TIMEOUT=30

usage() {
    echo "Usage: ${PROGNAME} [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Credentials : ${CREDENTIALS_FILE}"
    exit $UNKNOWN
}

while getopts "t:h" opt; do
    case "${opt}" in
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# Vérification du fichier de credentials
if [[ ! -r "${CREDENTIALS_FILE}" ]]; then
    echo "UNKNOWN - Fichier de credentials introuvable : ${CREDENTIALS_FILE}"
    exit $UNKNOWN
fi

source "${CREDENTIALS_FILE}"

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - Commande 'jq' introuvable"
    exit $UNKNOWN
fi

if ! command -v openstack &>/dev/null; then
    echo "UNKNOWN - Commande 'openstack' introuvable (paquet python3-openstackclient requis)"
    exit $UNKNOWN
fi

# Vérification de la connectivité à Keystone
token_check=$(timeout "${TIMEOUT}" openstack token issue -f value -c id 2>/dev/null) || {
    echo "CRITICAL - Impossible de s'authentifier auprès de Keystone (${OS_AUTH_URL:-non défini})"
    exit $CRITICAL
}

if [[ -z "${token_check}" ]]; then
    echo "CRITICAL - Authentification OpenStack échouée"
    exit $CRITICAL
fi

# Comptage des instances par statut
instances_json=$(timeout "${TIMEOUT}" openstack server list --all-projects \
    -f json 2>/dev/null) || {
    echo "CRITICAL - Impossible de lister les instances OpenStack"
    exit $CRITICAL
}

if ! jq -e 'type == "array"' <<< "${instances_json}" &>/dev/null; then
    echo "UNKNOWN - Réponse inattendue de 'openstack server list'"
    exit $UNKNOWN
fi
instances_active=$(jq -r '[.[] | select(.Status == "ACTIVE")] | length' <<< "${instances_json}")
instances_error=$(jq -r '[.[] | select(.Status == "ERROR")] | length' <<< "${instances_json}")
instances_stopped=$(jq -r '[.[] | select(.Status == "SHUTOFF")] | length' <<< "${instances_json}")

# Quotas vCPU
quota_output=$(timeout "${TIMEOUT}" openstack quota show -f json 2>/dev/null) || quota_output=""
vcpu_used=0
vcpu_total=0
if command -v jq &>/dev/null && [[ -n "${quota_output}" ]]; then
    vcpu_total=$(echo "${quota_output}" | jq -r '.cores // 0' 2>/dev/null) || vcpu_total=0
    # Les vCPUs utilisés nécessitent nova usage
    vcpu_used=$(timeout "${TIMEOUT}" openstack usage show --project "${OS_PROJECT_NAME:-admin}" \
        -f value -c VCPUs 2>/dev/null | awk '{print $1}') || vcpu_used=0
fi

vcpu_used=${vcpu_used:-0}
perfdata="'instances_active'=${instances_active} 'instances_error'=${instances_error} 'vcpu_used'=${vcpu_used} 'vcpu_total'=${vcpu_total}"

if (( instances_error > 0 )); then
    echo "CRITICAL - ${instances_error} instance(s) en erreur sur OpenStack | ${perfdata}"
    exit $CRITICAL
fi

echo "OK - OpenStack opérationnel : ${instances_active} actives, ${instances_stopped} arrêtées, ${instances_error} erreurs | ${perfdata}"
exit $OK
