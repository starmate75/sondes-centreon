#!/usr/bin/env bash
# =============================================================================
# NOM         : check_grub.sh
# DESCRIPTION : Vérifie l'intégrité du bootloader GRUB via hash SHA256
# USAGE       : check_grub.sh [-i] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-05-19
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# =============================================================================
# CONFIGURATION SUDO (requis pour l'utilisateur centreon) :
#
#   Créer le fichier /etc/sudoers.d/centreon-plugins-system :
#
#   sudo bash -c 'cat >> /etc/sudoers.d/centreon-plugins-system << EOF
#   # check_grub.sh
#   %monitoring ALL=(root) NOPASSWD: /usr/bin/sha256sum /boot/grub/grub.cfg
#   %monitoring ALL=(root) NOPASSWD: /usr/bin/sha256sum /boot/grub2/grub.cfg
#   EOF'
#   sudo chmod 440 /etc/sudoers.d/centreon-plugins-system
#
#   La sonde détecte automatiquement si sudo est nécessaire.
# =============================================================================
# INITIALISATION : Créer le fichier de référence au premier lancement
#
#   # Première exécution (crée automatiquement la référence et sort OK) :
#   /usr/lib/nagios/plugins/check_grub.sh
#
#   # Ou forcer la réinitialisation après une modification légitime :
#   /usr/lib/nagios/plugins/check_grub.sh -i
#
#   # Le fichier de référence est stocké dans :
#   /var/cache/centreon/grub.hash
#
# ATTENTION : Relancer avec -i après toute mise à jour de GRUB intentionnelle.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser la référence GRUB (premier lancement) :
#   ./check_grub.sh -i
#
#   Vérification normale :
#   ./check_grub.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_grub.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_grub]=/usr/lib/nagios/plugins/check_grub.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_grub
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_grub : /usr/lib/nagios/plugins/check_grub.sh
#   Commande Centreon :
#   check_grub
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Constantes ---
readonly CACHE_DIR="/var/cache/centreon"
readonly HASH_FILE="${CACHE_DIR}/grub.hash"

# --- Valeurs par défaut ---
TIMEOUT=10
reinitialiser=0

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-i] [-t <timeout>]"
    echo "  -i  Réinitialiser le hash de référence (après une mise à jour GRUB légitime)"
    echo "  -t  Timeout en secondes (défaut: 10)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "it:h" opt; do
    case "${opt}" in
        i) reinitialiser=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Détection du fichier grub.cfg ---
cfg_grub=""
if [[ -f /boot/grub/grub.cfg ]]; then
    cfg_grub="/boot/grub/grub.cfg"
elif [[ -f /boot/grub2/grub.cfg ]]; then
    cfg_grub="/boot/grub2/grub.cfg"
fi

# --- Vérification : fichier grub.cfg présent et non vide ---
if [[ -z "${cfg_grub}" ]]; then
    echo "CRITICAL - Fichier grub.cfg introuvable dans /boot/grub/ ou /boot/grub2/ | 'statut'=2;1;2;0;2"
    exit "${CRITICAL}"
fi

if [[ ! -s "${cfg_grub}" ]]; then
    echo "CRITICAL - Fichier grub.cfg vide : ${cfg_grub} | 'statut'=2;1;2;0;2"
    exit "${CRITICAL}"
fi

# --- Vérification des droits sur le répertoire de cache ---
if [[ ! -d "${CACHE_DIR}" ]]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${CACHE_DIR}"
        echo "UNKNOWN - Exécuter : sudo mkdir -p ${CACHE_DIR} && sudo chown centreon:centreon ${CACHE_DIR}"
        exit "${UNKNOWN}"
    }
fi

if [[ ! -w "${CACHE_DIR}" ]]; then
    echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture pour l'utilisateur courant"
    echo "UNKNOWN - Exécuter : sudo chown $(whoami):$(whoami) ${CACHE_DIR}"
    exit "${UNKNOWN}"
fi

# --- Calcul du hash SHA256 actuel (avec sudo si nécessaire) ---
if [[ -r "${cfg_grub}" ]]; then
    hash_actuel=$(timeout "${TIMEOUT}" sha256sum "${cfg_grub}" 2>/dev/null | awk '{print $1}')
else
    # Tenter avec sudo si le fichier n'est pas lisible directement
    hash_actuel=$(timeout "${TIMEOUT}" sudo sha256sum "${cfg_grub}" 2>/dev/null | awk '{print $1}')
fi

code_retour=$?

if [[ "${code_retour}" -eq 124 ]]; then
    echo "UNKNOWN - Timeout dépassé lors du calcul du hash SHA256"
    exit "${UNKNOWN}"
fi

if [[ -z "${hash_actuel}" ]]; then
    echo "UNKNOWN - Impossible de calculer le hash SHA256 de ${cfg_grub}"
    echo "UNKNOWN - Configurer sudo : voir bloc CONFIGURATION SUDO dans ce script"
    exit "${UNKNOWN}"
fi

# --- Mode réinitialisation (-i) ---
if [[ "${reinitialiser}" -eq 1 ]]; then
    echo "${hash_actuel}  ${cfg_grub}" > "${HASH_FILE}"
    if [[ $? -ne 0 ]]; then
        echo "UNKNOWN - Impossible d'écrire le fichier de référence : ${HASH_FILE}"
        exit "${UNKNOWN}"
    fi
    echo "OK - Hash de référence réinitialisé pour ${cfg_grub} (${hash_actuel:0:16}...) | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# --- Premier lancement : pas de hash de référence ---
if [[ ! -f "${HASH_FILE}" ]]; then
    echo "${hash_actuel}  ${cfg_grub}" > "${HASH_FILE}"
    if [[ $? -ne 0 ]]; then
        echo "UNKNOWN - Impossible de créer le fichier de référence : ${HASH_FILE}"
        exit "${UNKNOWN}"
    fi
    echo "OK - Premier lancement : hash de référence créé pour ${cfg_grub}. Relancer la sonde pour les prochaines vérifications. | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# --- Lecture du hash de référence ---
hash_reference=$(awk '{print $1}' "${HASH_FILE}" 2>/dev/null)

if [[ -z "${hash_reference}" ]]; then
    echo "UNKNOWN - Fichier de référence vide ou illisible : ${HASH_FILE}"
    exit "${UNKNOWN}"
fi

# --- Comparaison des hash ---
if [[ "${hash_actuel}" != "${hash_reference}" ]]; then
    echo "CRITICAL - Modification détectée de ${cfg_grub} ! Hash actuel (${hash_actuel:0:16}...) != référence (${hash_reference:0:16}...). Utiliser -i pour réinitialiser après une mise à jour légitime. | 'statut'=2;1;2;0;2"
    exit "${CRITICAL}"
else
    echo "OK - Intégrité de ${cfg_grub} vérifiée (hash SHA256 inchangé : ${hash_actuel:0:16}...) | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi
