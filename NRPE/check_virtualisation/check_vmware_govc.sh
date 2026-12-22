#!/usr/bin/env bash
# =============================================================================
# NOM         : check_vmware_govc.sh
# DESCRIPTION : Vérifie le statut des VMs VMware/vSphere via govc
# USAGE       : check_vmware_govc.sh [-H <vsphere_host>] [-n <vm_name>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# CONFIGURATION : Créer le fichier de credentials avant utilisation
#
#   sudo bash -c 'cat > /etc/centreon/vmware_credentials.conf << "EOF"
#   # Credentials VMware/vSphere - fichier créé le $(date +%Y-%m-%d)
#   GOVC_URL="https://vsphere.exemple.com"  # URL du serveur vSphere
#   GOVC_USERNAME="administrateur"          # Utilisateur vSphere
#   GOVC_PASSWORD="motdepasse"              # Mot de passe vSphere
#   GOVC_INSECURE="1"                       # 1 pour ignorer les certificats auto-signés
#   EOF'
#   sudo chmod 640 /etc/centreon/vmware_credentials.conf
#   sudo chown root:centreon /etc/centreon/vmware_credentials.conf
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de toutes les VMs (via credentials) :
#   ./check_vmware_govc.sh
#
#   Vérification d'une VM spécifique :
#   ./check_vmware_govc.sh -n ma_vm_windows
#
#   Avec URL vSphere explicite :
#   ./check_vmware_govc.sh -H https://vsphere.exemple.com -n ma_vm
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_vmware_govc.sh -n $_SERVICEVMNAME$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_vmware_govc]=/usr/lib/nagios/plugins/check_vmware_govc.sh -n $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_vmware_govc -a $_SERVICEVMNAME$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_vmware_govc : /usr/lib/nagios/plugins/check_vmware_govc.sh -n $ARG1$
#   Commande Centreon :
#   check_vmware_govc!$_SERVICEVMNAME$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=20
FICHIER_CREDENTIALS="/etc/centreon/vmware_credentials.conf"
NOM_VM=""
VSPHERE_HOST=""

# Variables credentials
GOVC_URL=""
GOVC_USERNAME=""
GOVC_PASSWORD=""
GOVC_INSECURE="1"

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-H <vsphere_host>] [-n <vm_name>] [-t <timeout>]"
    echo "  -H  URL/hôte vSphere (surcharge GOVC_URL du fichier de credentials)"
    echo "  -n  Nom de la VM spécifique à surveiller (défaut: toutes)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo ""
    echo "Credentials lus dans : ${FICHIER_CREDENTIALS}"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "H:n:t:h" opt; do
    case "${opt}" in
        H) VSPHERE_HOST="${OPTARG}" ;;
        n) NOM_VM="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Chargement du fichier de credentials
if [[ ! -f "${FICHIER_CREDENTIALS}" ]]; then
    echo "UNKNOWN - Fichier de credentials introuvable : ${FICHIER_CREDENTIALS}"
    exit "${UNKNOWN}"
fi

source "${FICHIER_CREDENTIALS}"

# Surcharge de l'URL si -H fourni
if [[ -n "${VSPHERE_HOST}" ]]; then
    GOVC_URL="${VSPHERE_HOST}"
fi

# Vérification des variables obligatoires
if [[ -z "${GOVC_URL}" ]]; then
    echo "UNKNOWN - GOVC_URL non défini dans ${FICHIER_CREDENTIALS}"
    exit "${UNKNOWN}"
fi
if [[ -z "${GOVC_USERNAME}" ]]; then
    echo "UNKNOWN - GOVC_USERNAME non défini dans ${FICHIER_CREDENTIALS}"
    exit "${UNKNOWN}"
fi
if [[ -z "${GOVC_PASSWORD}" ]]; then
    echo "UNKNOWN - GOVC_PASSWORD non défini dans ${FICHIER_CREDENTIALS}"
    exit "${UNKNOWN}"
fi

# Vérification que govc est disponible
if ! command -v govc &>/dev/null; then
    echo "UNKNOWN - govc introuvable dans le PATH (https://github.com/vmware/govmomi)"
    exit "${UNKNOWN}"
fi

# Export des variables d'environnement pour govc
export GOVC_URL
export GOVC_USERNAME
export GOVC_PASSWORD
export GOVC_INSECURE

# Test de connexion
if ! timeout "${TIMEOUT}" govc about &>/dev/null 2>&1; then
    echo "CRITICAL - Impossible de se connecter à vSphere (${GOVC_URL}) : vérifier les credentials ou la connectivité"
    exit "${CRITICAL}"
fi

# Surveillance d'une VM spécifique
if [[ -n "${NOM_VM}" ]]; then
    info_vm=$(timeout "${TIMEOUT}" govc vm.info "${NOM_VM}" 2>/dev/null || true)

    if [[ -z "${info_vm}" ]]; then
        echo "CRITICAL - La VM '${NOM_VM}' n'existe pas dans vSphere (${GOVC_URL})"
        exit "${CRITICAL}"
    fi

    statut_vm=$(awk 'tolower($0) ~ /power state:/ {print $NF; exit}' <<< "${info_vm}" || echo "unknown")

    case "${statut_vm}" in
        poweredOn)
            echo "OK - VM '${NOM_VM}' est allumée (poweredOn) | 'vms_on'=1 'vms_off'=0 'vms_error'=0"
            exit "${OK}"
            ;;
        poweredOff)
            echo "CRITICAL - VM '${NOM_VM}' est éteinte (poweredOff) | 'vms_on'=0 'vms_off'=1 'vms_error'=0"
            exit "${CRITICAL}"
            ;;
        suspended)
            echo "WARNING - VM '${NOM_VM}' est suspendue | 'vms_on'=0 'vms_off'=0 'vms_error'=1"
            exit "${WARNING}"
            ;;
        *)
            echo "UNKNOWN - VM '${NOM_VM}' dans un état inconnu : '${statut_vm}' | 'vms_on'=0 'vms_off'=0 'vms_error'=1"
            exit "${UNKNOWN}"
            ;;
    esac
fi

# Surveillance de toutes les VMs
vms_on=0
vms_off=0
vms_error=0
vms_problemes=()

while IFS= read -r ligne; do
    [[ -z "${ligne}" ]] && continue
    [[ "${ligne}" == "/" ]] && continue

    # Récupération du statut de chaque VM
    statut=$(timeout "${TIMEOUT}" govc vm.info "${ligne}" 2>/dev/null | awk 'tolower($0) ~ /power state:/ {print $NF; exit}' || echo "unknown")

    case "${statut}" in
        poweredOn)
            vms_on=$(( vms_on + 1 ))
            ;;
        poweredOff)
            vms_off=$(( vms_off + 1 ))
            ;;
        suspended)
            vms_error=$(( vms_error + 1 ))
            vms_problemes+=("${ligne} [suspendue]")
            ;;
        *)
            vms_error=$(( vms_error + 1 ))
            vms_problemes+=("${ligne} [${statut}]")
            ;;
    esac
done < <(timeout "${TIMEOUT}" govc ls /*/vm 2>/dev/null | grep -v '^\s*$' || true)

perfdata="'vms_on'=${vms_on} 'vms_off'=${vms_off} 'vms_error'=${vms_error}"

# Évaluation du résultat
if [[ "${vms_error}" -gt 0 ]]; then
    liste_ko=$(printf '%s, ' "${vms_problemes[@]}" | sed 's/, $//')
    echo "WARNING - vSphere ${GOVC_URL} : ${vms_on} VM(s) allumée(s), ${vms_off} éteinte(s), ${vms_error} en erreur : ${liste_ko} | ${perfdata}"
    exit "${WARNING}"
fi

echo "OK - vSphere ${GOVC_URL} : ${vms_on} VM(s) allumée(s), ${vms_off} éteinte(s) | ${perfdata}"
exit "${OK}"
