#!/usr/bin/env bash
# =============================================================================
# NOM         : check_cles_ssh.sh
# DESCRIPTION : Vérifie l'intégrité des clés SSH autorisées d'un utilisateur
# USAGE       : check_cles_ssh.sh -u <user> [-r] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# DATE        : 2026-12-22
# =============================================================================
# CONFIGURATION (droits sur le répertoire de cache) :
#
#   Créer et attribuer le répertoire de cache à l'utilisateur centreon :
#   sudo mkdir -p /var/cache/centreon
#   sudo chown centreon:centreon /var/cache/centreon
#   sudo chmod 750 /var/cache/centreon
#
#   Cette configuration est nécessaire pour TOUTES les sondes utilisant le cache.
# =============================================================================
# CONFIGURATION SUDO (le répertoire ~/.ssh d'un autre utilisateur est fermé) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /usr/bin/cat /home/<user>/.ssh/authorized_keys
#
#   Sans ce droit, la sonde sort en UNKNOWN.
# =============================================================================
# INITIALISATION :
#   Premier lancement : la référence est créée automatiquement et la sonde
#   retourne OK avec un message d'initialisation.
#
#   Pour réinitialiser la référence manuellement :
#     ./check_cles_ssh.sh -u <user> -r
#
#   La référence est stockée dans :
#     /var/cache/centreon/ssh_keys_<user>.hash
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser la référence pour un utilisateur (premier lancement) :
#   ./check_cles_ssh.sh -u deployer -r
#
#   Vérification normale :
#   ./check_cles_ssh.sh -u deployer
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cles_ssh.sh -u $_SERVICESSHUSER$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_cles_ssh]=/usr/lib/nagios/plugins/check_cles_ssh.sh -u $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_cles_ssh -a $_SERVICESSHUSER$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_cles_ssh : /usr/lib/nagios/plugins/check_cles_ssh.sh -u $ARG1$
#   Commande Centreon :
#   check_cles_ssh!$_SERVICESSHUSER$$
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
USER_CIBLE=""
RESET=0
CACHE_DIR="/var/cache/centreon"

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") -u <user> [-r] [-t <timeout>]"
    echo "  -u  Utilisateur dont vérifier les clés SSH autorisées [obligatoire]"
    echo "  -r  Réinitialiser la référence (met à jour le hash de référence)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "u:rt:h" opt; do
    case "${opt}" in
        u) USER_CIBLE="${OPTARG}" ;;
        r) RESET=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification de l'option obligatoire
if [[ -z "${USER_CIBLE}" ]]; then
    echo "UNKNOWN - L'option -u (utilisateur) est obligatoire"
    exit "${UNKNOWN}"
fi

# Vérification que l'utilisateur existe
if ! id "${USER_CIBLE}" &>/dev/null; then
    echo "UNKNOWN - L'utilisateur '${USER_CIBLE}' n'existe pas sur ce système"
    exit "${UNKNOWN}"
fi

# Détermination du répertoire home de l'utilisateur
home_user=$(getent passwd "${USER_CIBLE}" | cut -d: -f6)
if [[ -z "${home_user}" ]]; then
    echo "UNKNOWN - Impossible de déterminer le répertoire home de '${USER_CIBLE}'"
    exit "${UNKNOWN}"
fi

fichier_cles="${home_user}/.ssh/authorized_keys"
fichier_hash="${CACHE_DIR}/ssh_keys_${USER_CIBLE}.hash"

# Lecture du fichier, par sudo si le répertoire est fermé. Un répertoire
# intraversable fait échouer « -f » comme si le fichier était absent
contenu=""
fichier_absent=0
if [[ -r "${fichier_cles}" ]]; then
    contenu=$(timeout "${TIMEOUT}" cat "${fichier_cles}" 2>/dev/null; echo "code=$?")
elif [[ -x "${home_user}" && ! -e "${home_user}/.ssh" ]] || [[ -x "${home_user}/.ssh" && ! -e "${fichier_cles}" ]]; then
    fichier_absent=1
else
    contenu=$(timeout "${TIMEOUT}" sudo -n /usr/bin/cat "${fichier_cles}" 2>/dev/null; echo "code=$?")
fi

if [[ "${fichier_absent}" -eq 0 && "${contenu##*code=}" != "0" ]]; then
    echo "UNKNOWN - ${fichier_cles} illisible ou absent : droit sudo à vérifier (voir CONFIGURATION SUDO dans la sonde)"
    exit "${UNKNOWN}"
fi
contenu="${contenu%code=*}"

# Vérification que le fichier authorized_keys existe
if [[ "${fichier_absent}" -eq 1 ]]; then
    echo "OK - Aucun fichier authorized_keys pour l'utilisateur '${USER_CIBLE}' (${fichier_cles} absent) | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# Vérification des droits sur le répertoire de cache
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

# Calcul du hash actuel
hash_actuel=$(printf '%s' "${contenu}" | sha256sum | awk '{print $1}')
if [[ -z "${hash_actuel}" ]]; then
    echo "UNKNOWN - Impossible de calculer le hash SHA256 de ${fichier_cles}"
    exit "${UNKNOWN}"
fi

nb_cles=$(grep -vcE '^[[:space:]]*(#|$)' <<< "${contenu}")

# Mode réinitialisation
if [[ "${RESET}" -eq 1 ]]; then
    echo "${hash_actuel}" > "${fichier_hash}"
    echo "OK - Référence mise à jour pour '${USER_CIBLE}' (${nb_cles} clé(s) enregistrée(s) comme référence) | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# Premier lancement : création de la référence
if [[ ! -f "${fichier_hash}" ]]; then
    echo "${hash_actuel}" > "${fichier_hash}"
    echo "OK - Initialisation : référence créée pour '${USER_CIBLE}' avec ${nb_cles} clé(s). Relancer la sonde pour vérifier. | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# Lecture du hash de référence
hash_reference=$(cat "${fichier_hash}" 2>/dev/null)
if [[ -z "${hash_reference}" ]]; then
    echo "UNKNOWN - Fichier de référence illisible : ${fichier_hash}"
    exit "${UNKNOWN}"
fi

# Comparaison des hashes
if [[ "${hash_actuel}" != "${hash_reference}" ]]; then
    echo "CRITICAL - Les clés SSH autorisées de '${USER_CIBLE}' ont été modifiées depuis la référence ! (${nb_cles} clé(s) actuellement, utilisez -r pour mettre à jour la référence) | 'statut'=2;1;2;0;2"
    exit "${CRITICAL}"
else
    echo "OK - Clés SSH de '${USER_CIBLE}' inchangées (${nb_cles} clé(s) autorisée(s)) | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi
