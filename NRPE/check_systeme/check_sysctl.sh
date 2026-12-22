#!/usr/bin/env bash
# =============================================================================
# NOM         : check_sysctl.sh
# DESCRIPTION : Vérifie des valeurs sysctl par rapport à des valeurs attendues minimales
# USAGE       : check_sysctl.sh [-f <fichier_ref>] [-k <cle>] [-v <valeur>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification d'une clé sysctl unique :
#   ./check_sysctl.sh -k net.core.somaxconn -v 1024
#
#   Vérification via fichier de référence :
#   ./check_sysctl.sh -f /etc/centreon/sysctl_expected.conf
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sysctl.sh -k $_SERVICESYSCTLKEY$$ -v $_SERVICESYSCTLVAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_sysctl]=/usr/lib/nagios/plugins/check_sysctl.sh -k $ARG1$ -v $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_sysctl -a $_SERVICESYSCTLKEY$$ $_SERVICESYSCTLVAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_sysctl : /usr/lib/nagios/plugins/check_sysctl.sh -k $ARG1$ -v $ARG2$
#   Commande Centreon :
#   check_sysctl!$_SERVICESYSCTLKEY$$!$_SERVICESYSCTLVAL$$
#
# =============================================================================
# CONFIGURATION SUDO (requis si /var/cache/centreon n'appartient pas à l'utilisateur) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /bin/mkdir -p /var/cache/centreon
#   %monitoring ALL=(root) NOPASSWD: /bin/chown * /var/cache/centreon
#
#   sudo chmod 440 /etc/sudoers.d/monitoring-plugins-custom
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
readonly CACHE_DIR="/var/cache/centreon"
FICHIER_REF="${CACHE_DIR}/sysctl_reference.conf"
FICHIER_REF_EXPLICITE=false
CLE_UNIQUE=""
VALEUR_UNIQUE=""
TIMEOUT=10
INIT=false

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-f <fichier_ref>] [-i] [-k <cle>] [-v <valeur>] [-t <timeout>]"
    echo "  -f  Fichier de référence sysctl (défaut: ${FICHIER_REF})"
    echo "  -i  Initialise/réinitialise le fichier de référence avec les valeurs actuelles"
    echo "  -k  Clé sysctl à vérifier en ligne de commande"
    echo "  -v  Valeur minimale attendue pour la clé (-k)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Affiche cette aide"
    echo ""
    echo "Format du fichier de référence (clé=valeur) :"
    echo "  net.core.somaxconn=1024"
    echo "  vm.swappiness=60"
    echo ""
    echo "Premier lancement sans -f ni -k : crée automatiquement la référence et retourne OK."
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "f:ik:v:t:h" opt; do
    case "${opt}" in
        f) FICHIER_REF="${OPTARG}"; FICHIER_REF_EXPLICITE=true ;;
        i) INIT=true ;;
        k) CLE_UNIQUE="${OPTARG}" ;;
        v) VALEUR_UNIQUE="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Vérifier que sysctl est disponible
if ! command -v sysctl &>/dev/null; then
    echo "UNKNOWN - Commande 'sysctl' introuvable"
    exit "${UNKNOWN}"
fi

# Vérification et création du répertoire de cache (si chemin par défaut)
if [[ "${FICHIER_REF_EXPLICITE}" == false && -z "${CLE_UNIQUE}" ]]; then
    if [[ ! -d "${CACHE_DIR}" ]]; then
        mkdir -p "${CACHE_DIR}" 2>/dev/null || \
        sudo mkdir -p "${CACHE_DIR}" 2>/dev/null || {
            echo "UNKNOWN - Impossible de créer ${CACHE_DIR} (même avec sudo)"
            exit "${UNKNOWN}"
        }
        sudo chown "$(whoami):$(whoami)" "${CACHE_DIR}" 2>/dev/null || true
    fi
    if [[ ! -w "${CACHE_DIR}" ]]; then
        sudo chown "$(whoami):$(whoami)" "${CACHE_DIR}" 2>/dev/null || {
            echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture"
            exit "${UNKNOWN}"
        }
    fi
fi

# Mode initialisation : créer ou mettre à jour le fichier de référence
if [[ "${INIT}" == true ]]; then
    sysctl -a 2>/dev/null | grep -v '^#' | sed 's/ = /=/' | sort > "${FICHIER_REF}" || {
        echo "UNKNOWN - Impossible d'écrire dans ${FICHIER_REF}"
        exit "${UNKNOWN}"
    }
    nb_params=$(wc -l < "${FICHIER_REF}")
    echo "OK - Référence sysctl initialisée avec ${nb_params} paramètres dans ${FICHIER_REF} | valeurs_ko=0 valeurs_ok=${nb_params}"
    exit "${OK}"
fi

# Vérification d'une clé unique via ligne de commande
if [[ -n "${CLE_UNIQUE}" ]]; then
    if [[ -z "${VALEUR_UNIQUE}" ]]; then
        echo "UNKNOWN - Option -v (valeur) obligatoire avec -k"
        exit "${UNKNOWN}"
    fi

    valeur_actuelle=$(timeout "${TIMEOUT}" sysctl -n "${CLE_UNIQUE}" 2>/dev/null)
    if [[ $? -ne 0 ]] || [[ -z "${valeur_actuelle}" ]]; then
        echo "UNKNOWN - Clé sysctl introuvable : ${CLE_UNIQUE} | valeurs_ko=1 valeurs_ok=0"
        exit "${UNKNOWN}"
    fi

    if [[ "${valeur_actuelle}" =~ ^[0-9]+$ ]] && [[ "${VALEUR_UNIQUE}" =~ ^[0-9]+$ ]]; then
        if [[ ${valeur_actuelle} -lt ${VALEUR_UNIQUE} ]]; then
            echo "CRITICAL - ${CLE_UNIQUE}=${valeur_actuelle} (attendu >= ${VALEUR_UNIQUE}) | valeurs_ko=1 valeurs_ok=0"
            exit "${CRITICAL}"
        else
            echo "OK - ${CLE_UNIQUE}=${valeur_actuelle} (attendu >= ${VALEUR_UNIQUE}) | valeurs_ko=0 valeurs_ok=1"
            exit "${OK}"
        fi
    else
        # Comparaison exacte pour les valeurs non numériques
        if [[ "${valeur_actuelle}" != "${VALEUR_UNIQUE}" ]]; then
            echo "CRITICAL - ${CLE_UNIQUE}='${valeur_actuelle}' (attendu: '${VALEUR_UNIQUE}') | valeurs_ko=1 valeurs_ok=0"
            exit "${CRITICAL}"
        else
            echo "OK - ${CLE_UNIQUE}='${valeur_actuelle}' conforme | valeurs_ko=0 valeurs_ok=1"
            exit "${OK}"
        fi
    fi
fi

# Vérification depuis le fichier de référence
if [[ ! -f "${FICHIER_REF}" ]]; then
    # Auto-initialisation si fichier par défaut absent et pas de -k
    if [[ "${FICHIER_REF_EXPLICITE}" == false && -z "${CLE_UNIQUE}" ]]; then
        sysctl -a 2>/dev/null | grep -v '^#' | sed 's/ = /=/' | sort > "${FICHIER_REF}" 2>/dev/null || {
            echo "UNKNOWN - Impossible de créer le fichier de référence ${FICHIER_REF}"
            exit "${UNKNOWN}"
        }
        nb_params=$(wc -l < "${FICHIER_REF}")
        echo "OK - Initialisation : référence créée avec ${nb_params} paramètres. Relancer pour vérifier. | valeurs_ko=0 valeurs_ok=${nb_params}"
        exit "${OK}"
    fi
    echo "UNKNOWN - Fichier de référence sysctl introuvable : ${FICHIER_REF}"
    exit "${UNKNOWN}"
fi

valeurs_ok=0
valeurs_ko=0
messages_ko=()

# Lire le fichier de référence ligne par ligne
while IFS= read -r ligne; do
    # Ignorer les commentaires et lignes vides
    [[ "${ligne}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${ligne// /}" ]] && continue

    # Extraire la clé et la valeur attendue
    cle=$(echo "${ligne}" | cut -d'=' -f1 | tr -d ' ')
    valeur_attendue=$(echo "${ligne}" | cut -d'=' -f2- | tr -d ' ')

    [[ -z "${cle}" ]] && continue
    [[ -z "${valeur_attendue}" ]] && continue

    # Lire la valeur actuelle
    valeur_actuelle=$(timeout "${TIMEOUT}" sysctl -n "${cle}" 2>/dev/null)
    if [[ $? -ne 0 ]] || [[ -z "${valeur_actuelle}" ]]; then
        messages_ko+=("${cle} : clé introuvable")
        ((valeurs_ko++))
        continue
    fi

    # Comparaison selon le type de valeur
    if [[ "${valeur_actuelle}" =~ ^[0-9]+$ ]] && [[ "${valeur_attendue}" =~ ^[0-9]+$ ]]; then
        # Comparaison numérique : valeur_actuelle >= valeur_attendue
        if [[ ${valeur_actuelle} -lt ${valeur_attendue} ]]; then
            messages_ko+=("${cle}=${valeur_actuelle} (attendu >= ${valeur_attendue})")
            ((valeurs_ko++))
        else
            ((valeurs_ok++))
        fi
    else
        # Comparaison exacte pour les valeurs non numériques
        if [[ "${valeur_actuelle}" != "${valeur_attendue}" ]]; then
            messages_ko+=("${cle}='${valeur_actuelle}' (attendu: '${valeur_attendue}')")
            ((valeurs_ko++))
        else
            ((valeurs_ok++))
        fi
    fi
done < "${FICHIER_REF}"

if [[ $((valeurs_ok + valeurs_ko)) -eq 0 ]]; then
    echo "UNKNOWN - Aucune clé sysctl à vérifier dans ${FICHIER_REF}"
    exit "${UNKNOWN}"
fi

perfdata="valeurs_ko=${valeurs_ko} valeurs_ok=${valeurs_ok}"

if [[ ${valeurs_ko} -gt 0 ]]; then
    details=$(printf '%s, ' "${messages_ko[@]}" | sed 's/, $//')
    echo "CRITICAL - ${valeurs_ko} valeur(s) sysctl non conforme(s) : ${details} | ${perfdata}"
    exit "${CRITICAL}"
else
    echo "OK - Toutes les valeurs sysctl sont conformes (${valeurs_ok} vérification(s)) | ${perfdata}"
    exit "${OK}"
fi
