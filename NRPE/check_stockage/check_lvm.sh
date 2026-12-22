#!/usr/bin/env bash
# =============================================================================
# NOM         : check_lvm.sh
# DESCRIPTION : Vérifie l'espace libre dans les Volume Groups LVM
# USAGE       : check_lvm.sh [-v <vg_name>] [-w <warn_gb>] [-c <crit_gb>] [-z] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.4
# DATE        : 2026-12-22
# =============================================================================
# CONFIGURATION SUDO (requis pour l'utilisateur centreon) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /sbin/vgs
#   %monitoring ALL=(root) NOPASSWD: /sbin/lvs
#   %monitoring ALL=(root) NOPASSWD: /usr/sbin/vgs
#   %monitoring ALL=(root) NOPASSWD: /usr/sbin/lvs
#
#   sudo chmod 440 /etc/sudoers.d/monitoring-plugins-custom
#
#   La sonde détecte automatiquement si sudo est nécessaire.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de tous les VG (seuils par défaut 10Go/5Go) :
#   ./check_lvm.sh
#
#   Vérification d'un VG spécifique avec seuils personnalisés :
#   ./check_lvm.sh -v home-vg -w 50 -c 20
#
#   VG intentionnellement plein (0 Go libre = OK, prod normal) :
#   ./check_lvm.sh -v home-vg -z
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_lvm.sh -v $_SERVICEVGNAME$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#   Avec option zéro autorisé :
#   $USER1$/check_lvm.sh -v $_SERVICEVGNAME$$ -z
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_lvm_vg]=/usr/lib/nagios/plugins/check_lvm.sh -v $ARG1$ -w $ARG2$ -c $ARG3$
#   command[check_lvm_vg_full]=/usr/lib/nagios/plugins/check_lvm.sh -v $ARG1$ -z
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_lvm_vg -a $_SERVICEVGNAME$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_lvm_vg_full -a $_SERVICEVGNAME$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_lvm_vg : /usr/lib/nagios/plugins/check_lvm.sh -v $ARG1$ -w $ARG2$ -c $ARG3$
#   check_lvm_vg_full : /usr/lib/nagios/plugins/check_lvm.sh -v $ARG1$ -z
#   Commande Centreon :
#   check_lvm_vg!$_SERVICEVGNAME$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#   check_lvm_vg_full!$_SERVICEVGNAME$$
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
VG_NAME=""
WARN_GB=10
CRIT_GB=5
ZERO_OK=0

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-v <vg_name>] [-w <warn_gb>] [-c <crit_gb>] [-z] [-t <timeout>]"
    echo "  -v  Nom du Volume Group à vérifier (défaut: tous)"
    echo "  -w  Seuil WARNING si espace libre < X Go (défaut: ${WARN_GB})"
    echo "  -c  Seuil CRITICAL si espace libre < X Go (défaut: ${CRIT_GB})"
    echo "  -z  0 Go libre = OK (VG intentionnellement plein)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "v:w:c:zt:h" opt; do
    case "${opt}" in
        v) VG_NAME="${OPTARG}" ;;
        w) WARN_GB="${OPTARG}" ;;
        c) CRIT_GB="${OPTARG}" ;;
        z) ZERO_OK=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification que les seuils sont cohérents
if [[ ${WARN_GB} -le ${CRIT_GB} ]]; then
    echo "UNKNOWN - Le seuil WARNING (${WARN_GB}Go) doit être supérieur au seuil CRITICAL (${CRIT_GB}Go)"
    exit "${UNKNOWN}"
fi

# Vérifier si vgs est disponible
if ! timeout 10 vgs --version &>/dev/null 2>&1; then
    echo "UNKNOWN - Commande 'vgs' introuvable. LVM est-il installé ?"
    exit "${UNKNOWN}"
fi

# Déterminer si sudo est nécessaire pour vgs/lvs
# On teste si vgs retourne des données sans sudo (pas juste si la commande existe)
if vgs --noheadings 2>/dev/null | grep -q .; then
    CMD_VGS="vgs"
else
    CMD_VGS="sudo /usr/sbin/vgs"
fi

# Récupérer les données des Volume Groups
if [[ -n "${VG_NAME}" ]]; then
    sortie_vgs=$(timeout "${TIMEOUT}" ${CMD_VGS} --noheadings --units b --nosuffix \
        -o vg_name,vg_size,vg_free "${VG_NAME}" 2>/dev/null)
else
    sortie_vgs=$(timeout "${TIMEOUT}" ${CMD_VGS} --noheadings --units b --nosuffix \
        -o vg_name,vg_size,vg_free 2>/dev/null)
fi

if [[ $? -ne 0 ]] || [[ -z "${sortie_vgs}" ]]; then
    if [[ -n "${VG_NAME}" ]]; then
        echo "UNKNOWN - Volume Group '${VG_NAME}' introuvable ou erreur LVM"
    else
        echo "UNKNOWN - Aucun Volume Group LVM trouvé ou erreur LVM"
        echo "UNKNOWN - Si vgs nécessite root : voir bloc CONFIGURATION SUDO dans ce script"
    fi
    exit "${UNKNOWN}"
fi

# Seuils convertis en Mo pour la comparaison entière (évite la virgule flottante)
warn_mb=$(( WARN_GB * 1024 ))
crit_mb=$(( CRIT_GB * 1024 ))

# Compteurs et messages
etat_global="${OK}"
messages=()
perfdata_parts=()

# Traitement de chaque Volume Group
while IFS= read -r ligne; do
    ligne=$(echo "${ligne}" | sed 's/^[[:space:]]*//')
    [[ -z "${ligne}" ]] && continue

    vg_nom=$(echo "${ligne}" | awk '{print $1}')
    vg_taille_b=$(echo "${ligne}" | awk '{print $2}')
    vg_libre_b=$(echo "${ligne}" | awk '{print $3}')

    if ! [[ "${vg_taille_b}" =~ ^[0-9]+$ ]] || ! [[ "${vg_libre_b}" =~ ^[0-9]+$ ]]; then
        messages+=("VG ${vg_nom} : données illisibles")
        [[ ${etat_global} -eq ${OK} ]] && etat_global="${UNKNOWN}"
        continue
    fi

    if [[ ${vg_taille_b} -eq 0 ]]; then
        messages+=("VG ${vg_nom} : taille nulle")
        [[ ${etat_global} -eq ${OK} ]] && etat_global="${UNKNOWN}"
        continue
    fi

    vg_libre_gb=$(LC_ALL=C awk -v o="${vg_libre_b}" 'BEGIN { printf "%.2f", o / 1073741824 }')
    vg_taille_gb=$(LC_ALL=C awk -v o="${vg_taille_b}" 'BEGIN { printf "%.2f", o / 1073741824 }')
    vg_libre_mb=$(( vg_libre_b / 1048576 ))

    perfdata_parts+=("'${vg_nom}_libre_gb'=${vg_libre_gb}gb;${WARN_GB};${CRIT_GB};0;${vg_taille_gb}")

    if [[ ${ZERO_OK} -eq 1 ]] && [[ ${vg_libre_b} -eq 0 ]]; then
        messages+=("OK VG ${vg_nom} : intentionnellement plein (0 Go libre / ${vg_taille_gb}GB)")
    elif [[ ${vg_libre_mb} -lt ${crit_mb} ]]; then
        messages+=("CRITICAL VG ${vg_nom} : ${vg_libre_gb}GB libres / ${vg_taille_gb}GB")
        etat_global="${CRITICAL}"
    elif [[ ${vg_libre_mb} -lt ${warn_mb} ]]; then
        messages+=("WARNING VG ${vg_nom} : ${vg_libre_gb}GB libres / ${vg_taille_gb}GB")
        if [[ ${etat_global} -ne ${CRITICAL} ]]; then
            etat_global="${WARNING}"
        fi
    else
        messages+=("OK VG ${vg_nom} : ${vg_libre_gb}GB libres / ${vg_taille_gb}GB")
    fi
done <<< "${sortie_vgs}"

# Aucun VG traité
if [[ ${#messages[@]} -eq 0 ]]; then
    echo "UNKNOWN - Aucun Volume Group LVM valide trouvé"
    exit "${UNKNOWN}"
fi

# Construction de la perfdata
perfdata=$(printf "%s " "${perfdata_parts[@]}")
perfdata="${perfdata% }"

message_joint=$(printf '%s, ' "${messages[@]}" | sed 's/, $//')

case "${etat_global}" in
    "${CRITICAL}")
        echo "CRITICAL - Espace LVM insuffisant : ${message_joint} | ${perfdata}"
        exit "${CRITICAL}"
        ;;
    "${WARNING}")
        echo "WARNING - Espace LVM faible : ${message_joint} | ${perfdata}"
        exit "${WARNING}"
        ;;
    "${UNKNOWN}")
        echo "UNKNOWN - LVM : ${message_joint} | ${perfdata}"
        exit "${UNKNOWN}"
        ;;
    *)
        echo "OK - Espace LVM suffisant : ${message_joint} | ${perfdata}"
        exit "${OK}"
        ;;
esac
