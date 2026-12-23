#!/usr/bin/env bash
# =============================================================================
# NOM         : check_proxmox.sh
# DESCRIPTION : Vérifie l'état d'un cluster Proxmox via l'API REST
# USAGE       : check_proxmox.sh [-H <host>] [-u <user>] [-p <password>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# DATE        : 2026-12-23
# =============================================================================
# CONFIGURATION : Créer le fichier de credentials avant utilisation
#
#   sudo bash -c 'cat > /etc/centreon/proxmox_credentials.conf << "EOF"
#   # Credentials Proxmox - fichier créé le $(date +%Y-%m-%d)
#   PROXMOX_HOST="10.172.120.185"     # Adresse IP ou FQDN du serveur Proxmox
#   PROXMOX_USER="root@pam"         # Utilisateur Proxmox (format user@realm)
#   PROXMOX_PASSWORD="motdepasse"   # Mot de passe Proxmox
#   EOF'
#   sudo chmod 640 /etc/centreon/proxmox_credentials.conf
#   sudo chown root:centreon /etc/centreon/proxmox_credentials.conf
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification via fichier de credentials :
#   ./check_proxmox.sh
#
#   Avec surcharge de l'hôte :
#   ./check_proxmox.sh -H 10.172.120.185
#
#   Avec credentials explicites :
#   ./check_proxmox.sh -H 10.172.120.185 -u root@pam -p secret
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_proxmox.sh -H $HOSTADDRESS$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_proxmox]=/usr/lib/nagios/plugins/check_proxmox.sh -H $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_proxmox -a $HOSTADDRESS$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_proxmox : /usr/lib/nagios/plugins/check_proxmox.sh -H $ARG1$
#   Commande Centreon :
#   check_proxmox!$HOSTADDRESS$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=15
FICHIER_CREDENTIALS="/etc/centreon/proxmox_credentials.conf"

# Variables credentials (surchargeables par les options)
PROXMOX_HOST=""
PROXMOX_USER=""
PROXMOX_PASSWORD=""

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-H <host>] [-u <user>] [-p <password>] [-t <timeout>]"
    echo "  -H  Hôte Proxmox (surcharge PROXMOX_HOST du fichier de credentials)"
    echo "  -u  Utilisateur Proxmox (surcharge PROXMOX_USER)"
    echo "  -p  Mot de passe (surcharge PROXMOX_PASSWORD)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo ""
    echo "Credentials par défaut lus dans : ${FICHIER_CREDENTIALS}"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "H:u:p:t:h" opt; do
    case "${opt}" in
        H) PROXMOX_HOST="${OPTARG}" ;;
        u) PROXMOX_USER="${OPTARG}" ;;
        p) PROXMOX_PASSWORD="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Chargement des credentials depuis le fichier de configuration
if [[ -f "${FICHIER_CREDENTIALS}" ]]; then
    source "${FICHIER_CREDENTIALS}"
else
    # Si pas de fichier et pas d'options fournies → erreur
    if [[ -z "${PROXMOX_HOST}" ]] || [[ -z "${PROXMOX_USER}" ]] || [[ -z "${PROXMOX_PASSWORD}" ]]; then
        echo "UNKNOWN - Fichier de credentials introuvable : ${FICHIER_CREDENTIALS} (et options -H/-u/-p non fournies)"
        exit "${UNKNOWN}"
    fi
fi

# Vérification des variables obligatoires
if [[ -z "${PROXMOX_HOST}" ]]; then
    echo "UNKNOWN - PROXMOX_HOST non défini (option -H ou fichier de credentials)"
    exit "${UNKNOWN}"
fi
if [[ -z "${PROXMOX_USER}" ]]; then
    echo "UNKNOWN - PROXMOX_USER non défini (option -u ou fichier de credentials)"
    exit "${UNKNOWN}"
fi
if [[ -z "${PROXMOX_PASSWORD}" ]]; then
    echo "UNKNOWN - PROXMOX_PASSWORD non défini (option -p ou fichier de credentials)"
    exit "${UNKNOWN}"
fi

# Vérification que curl et jq sont disponibles
if ! command -v curl &>/dev/null; then
    echo "UNKNOWN - curl introuvable dans le PATH"
    exit "${UNKNOWN}"
fi
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - jq introuvable dans le PATH"
    exit "${UNKNOWN}"
fi

BASE_URL="https://${PROXMOX_HOST}:8006/api2/json"

# Authentification : obtention du ticket PVEAuthCookie
auth_response=$(timeout "${TIMEOUT}" curl -s -k -X POST \
    "${BASE_URL}/access/ticket" \
    --config <(option_curl data "username=${PROXMOX_USER}&password=${PROXMOX_PASSWORD}") \
    2>/dev/null)

if [[ -z "${auth_response}" ]]; then
    echo "CRITICAL - Impossible de joindre l'API Proxmox sur ${PROXMOX_HOST}:8006"
    exit "${CRITICAL}"
fi

ticket=$(echo "${auth_response}" | jq -r '.data.ticket // empty' 2>/dev/null)
csrf_token=$(echo "${auth_response}" | jq -r '.data.CSRFPreventionToken // empty' 2>/dev/null)

if [[ -z "${ticket}" ]]; then
    echo "CRITICAL - Échec d'authentification sur Proxmox (${PROXMOX_HOST}) : identifiants incorrects ou API inaccessible"
    exit "${CRITICAL}"
fi

# Récupération du statut du cluster
cluster_status=$(timeout "${TIMEOUT}" curl -s -k \
    --config <(option_curl header "Cookie: PVEAuthCookie=${ticket}") \
    "${BASE_URL}/cluster/status" \
    2>/dev/null)

if [[ -z "${cluster_status}" ]]; then
    echo "CRITICAL - Impossible de récupérer le statut du cluster Proxmox"
    exit "${CRITICAL}"
fi

# Analyse du statut des nœuds
nodes_online=0
nodes_offline=0
nodes_offline_list=()

while IFS= read -r ligne; do
    nom=$(echo "${ligne}" | jq -r '.name // empty')
    online=$(echo "${ligne}" | jq -r '.online // empty')
    type=$(echo "${ligne}" | jq -r '.type // empty')

    [[ "${type}" != "node" ]] && continue
    [[ -z "${nom}" ]] && continue

    if [[ "${online}" == "1" ]]; then
        nodes_online=$(( nodes_online + 1 ))
    else
        nodes_offline=$(( nodes_offline + 1 ))
        nodes_offline_list+=("${nom}")
    fi
done < <(echo "${cluster_status}" | jq -c '.data[]' 2>/dev/null)

# Récupération des VMs
vms_running=0
vms_stopped=0

vms_data=$(timeout "${TIMEOUT}" curl -s -k \
    --config <(option_curl header "Cookie: PVEAuthCookie=${ticket}") \
    "${BASE_URL}/cluster/resources?type=vm" \
    2>/dev/null)

while IFS= read -r vm; do
    statut_vm=$(echo "${vm}" | jq -r '.status // empty')
    case "${statut_vm}" in
        running) vms_running=$(( vms_running + 1 )) ;;
        stopped) vms_stopped=$(( vms_stopped + 1 )) ;;
    esac
done < <(echo "${vms_data}" | jq -c '.data[] | select(.type == "qemu")' 2>/dev/null)

# Récupération des conteneurs LXC
cts_running=0

while IFS= read -r ct; do
    statut_ct=$(echo "${ct}" | jq -r '.status // empty')
    [[ "${statut_ct}" == "running" ]] && cts_running=$(( cts_running + 1 ))
done < <(echo "${vms_data}" | jq -c '.data[] | select(.type == "lxc")' 2>/dev/null)

perfdata="'nodes_online'=${nodes_online} 'vms_running'=${vms_running} 'vms_stopped'=${vms_stopped} 'cts_running'=${cts_running}"

# Évaluation du résultat
if [[ "${nodes_offline}" -gt 0 ]]; then
    liste_ko=$(printf '%s, ' "${nodes_offline_list[@]}" | sed 's/, $//')
    echo "CRITICAL - ${nodes_offline} nœud(s) hors ligne : ${liste_ko} (${nodes_online} en ligne, ${vms_running} VMs actives) | ${perfdata}"
    exit "${CRITICAL}"
fi

echo "OK - Cluster Proxmox ${PROXMOX_HOST} : ${nodes_online} nœud(s) en ligne, ${vms_running} VM(s) actives, ${vms_stopped} arrêtée(s), ${cts_running} CT(s) actif(s) | ${perfdata}"
exit "${OK}"
