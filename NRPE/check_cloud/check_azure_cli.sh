#!/usr/bin/env bash
# =============================================================================
# NOM         : check_azure_cli.sh
# DESCRIPTION : Surveille des ressources Azure via le CLI az
# USAGE       : check_azure_cli.sh [-g <resource_group>] [-n <vm_name>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# CONFIGURATION : Service Principal Azure
#
#   sudo bash -c 'cat > /etc/centreon/azure_credentials.conf << EOF
#   # Credentials Azure Service Principal - créé le $(date +%Y-%m-%d)
#   AZURE_TENANT_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
#   AZURE_CLIENT_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
#   AZURE_CLIENT_SECRET="votre_secret_client"
#   AZURE_SUBSCRIPTION_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
#   EOF'
#   sudo chmod 640 /etc/centreon/azure_credentials.conf
#   sudo chown root:centreon /etc/centreon/azure_credentials.conf
#
# VÉRIFICATION : check_azure_cli.sh -t 30
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification globale de toutes les VMs Azure :
#   ./check_azure_cli.sh
#
#   Vérification d'un groupe de ressources spécifique :
#   ./check_azure_cli.sh -g mon-groupe-rg
#
#   Vérification d'une VM spécifique :
#   ./check_azure_cli.sh -g mon-groupe-rg -n ma-vm-linux
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_azure_cli.sh -g $_SERVICEAZURERGROUP$ -n $_SERVICEAZUREVM$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_azure_cli]=/usr/lib/nagios/plugins/check_azure_cli.sh -g $ARG1$ -n $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_azure_cli -a $_SERVICEAZURERGROUP$ $_SERVICEAZUREVM$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_azure_cli : /usr/lib/nagios/plugins/check_azure_cli.sh -g $ARG1$ -n $ARG2$
#   Commande Centreon :
#   check_azure_cli!$_SERVICEAZURERGROUP$!$_SERVICEAZUREVM$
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
readonly CREDENTIALS_FILE="/etc/centreon/azure_credentials.conf"

TIMEOUT=30
RESOURCE_GROUP=""
VM_NAME=""

usage() {
    echo "Usage: ${PROGNAME} [-g <resource_group>] [-n <vm_name>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -g  Groupe de ressources Azure (optionnel, surveille tout si absent)"
    echo "  -n  Nom de la VM à surveiller (optionnel)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Credentials : ${CREDENTIALS_FILE}"
    exit $UNKNOWN
}

while getopts "g:n:t:h" opt; do
    case "${opt}" in
        g) RESOURCE_GROUP="${OPTARG}" ;;
        n) VM_NAME="${OPTARG}" ;;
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

if [[ -z "${AZURE_TENANT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_ID:-}" ]] || \
   [[ -z "${AZURE_CLIENT_SECRET:-}" ]]; then
    echo "UNKNOWN - Credentials Azure incomplets dans ${CREDENTIALS_FILE}"
    exit $UNKNOWN
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - Commande 'jq' introuvable"
    exit $UNKNOWN
fi

if ! command -v az &>/dev/null; then
    echo "UNKNOWN - Commande 'az' introuvable (paquet azure-cli requis)"
    exit $UNKNOWN
fi

# Authentification Service Principal
# « @fichier » : az lit le secret dans le tube au lieu de l'exposer dans la liste des processus
timeout "${TIMEOUT}" az login --service-principal \
    --tenant "${AZURE_TENANT_ID}" \
    --username "${AZURE_CLIENT_ID}" \
    --password @<(printf '%s' "${AZURE_CLIENT_SECRET}") \
    --output none 2>/dev/null || {
    echo "CRITICAL - Authentification Azure échouée (Service Principal)"
    exit $CRITICAL
}

if [[ -n "${AZURE_SUBSCRIPTION_ID:-}" ]]; then
    az account set --subscription "${AZURE_SUBSCRIPTION_ID}" --output none 2>/dev/null || true
fi

# Surveillance d'une VM spécifique
if [[ -n "${VM_NAME}" ]]; then
    vm_args=("vm" "show" "--name" "${VM_NAME}" "--output" "json")
    [[ -n "${RESOURCE_GROUP}" ]] && vm_args+=("--resource-group" "${RESOURCE_GROUP}")

    vm_data=$(timeout "${TIMEOUT}" az "${vm_args[@]}" 2>/dev/null) || {
        echo "CRITICAL - VM '${VM_NAME}' introuvable ou inaccessible"
        exit $CRITICAL
    }

    # Statut de la VM
    power_state=$(timeout "${TIMEOUT}" az vm get-instance-view \
        --name "${VM_NAME}" \
        ${RESOURCE_GROUP:+--resource-group "${RESOURCE_GROUP}"} \
        --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus" \
        --output tsv 2>/dev/null) || power_state="inconnu"

    perfdata="'vms_running'=1 'vms_deallocated'=0"

    if echo "${power_state}" | grep -qi "running\|démarré"; then
        echo "OK - VM '${VM_NAME}' : ${power_state} | ${perfdata}"
        exit $OK
    elif echo "${power_state}" | grep -qi "deallocated\|arrêté\|stopped"; then
        perfdata="'vms_running'=0 'vms_deallocated'=1"
        echo "CRITICAL - VM '${VM_NAME}' : ${power_state} (désallouée) | ${perfdata}"
        exit $CRITICAL
    else
        echo "WARNING - VM '${VM_NAME}' : statut inconnu (${power_state}) | ${perfdata}"
        exit $WARNING
    fi
fi

# Surveillance globale des VMs
vm_list_args=("vm" "list" "--output" "json" "--show-details")
[[ -n "${RESOURCE_GROUP}" ]] && vm_list_args+=("--resource-group" "${RESOURCE_GROUP}")

vms_data=$(timeout "${TIMEOUT}" az "${vm_list_args[@]}" 2>/dev/null) || {
    echo "CRITICAL - Impossible de lister les VMs Azure"
    exit $CRITICAL
}

if ! jq -e 'type == "array"' <<< "${vms_data}" &>/dev/null; then
    echo "UNKNOWN - Réponse inattendue de 'az vm list'"
    exit $UNKNOWN
fi
vms_running=$(jq -r '[.[] | select(.powerState == "VM running")] | length' <<< "${vms_data}")
vms_deallocated=$(jq -r '[.[] | select(.powerState == "VM deallocated")] | length' <<< "${vms_data}")

# Disques non attachés
disques_libres=$(timeout "${TIMEOUT}" az disk list \
    ${RESOURCE_GROUP:+--resource-group "${RESOURCE_GROUP}"} \
    --query "[?diskState=='Unattached'] | length(@)" \
    --output tsv 2>/dev/null)
if ! [[ "${disques_libres}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Disques Azure illisibles (droit Microsoft.Compute/disks/read manquant ?)"
    exit $UNKNOWN
fi

perfdata="'vms_running'=${vms_running} 'vms_deallocated'=${vms_deallocated} 'disques_non_attaches'=${disques_libres:-0}"

info_rg=""
[[ -n "${RESOURCE_GROUP}" ]] && info_rg=" (RG: ${RESOURCE_GROUP})"

echo "OK - Azure${info_rg} : ${vms_running} VM(s) actives, ${vms_deallocated} désallouées, ${disques_libres:-0} disque(s) libre(s) | ${perfdata}"
exit $OK
