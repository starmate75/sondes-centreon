#!/usr/bin/env bash
# =============================================================================
# NOM         : check_erreurs_dmesg.sh
# DESCRIPTION : Détecte les nouvelles erreurs kernel dans dmesg depuis la dernière vérification
# USAGE       : check_erreurs_dmesg.sh [-k <pattern_ignore>] [-w <nb_err>] [-c <nb_err>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# INITIALISATION :
#   Option -i : réinitialise le cache (efface les erreurs déjà vues)
#   Premier lancement : crée le cache et sort OK
#
#   Pour initialiser manuellement :
#     mkdir -p /var/cache/centreon
#     rm -f /var/cache/centreon/dmesg.cache
#     ./check_erreurs_dmesg.sh  # premier lancement créera le cache
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser le cache (premier lancement) :
#   ./check_erreurs_dmesg.sh -i
#
#   Vérification normale :
#   ./check_erreurs_dmesg.sh
#
#   Avec seuils et patterns à ignorer :
#   ./check_erreurs_dmesg.sh -w 1 -c 10 -k "ata,acpi"
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_erreurs_dmesg.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_erreurs_dmesg]=/usr/lib/nagios/plugins/check_erreurs_dmesg.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_erreurs_dmesg -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_erreurs_dmesg : /usr/lib/nagios/plugins/check_erreurs_dmesg.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_erreurs_dmesg!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
TIMEOUT=30
WARN_ERREURS=1
CRIT_ERREURS=5
PATTERNS_IGNORE=""
REINIT=0
CACHE_DIR="/var/cache/centreon"
CACHE_FILE="${CACHE_DIR}/dmesg.cache"

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-k <pattern_ignore>] [-w <nb_err>] [-c <nb_err>] [-t <timeout>] [-i]"
    echo "  -k  Patterns à ignorer (faux positifs, séparés par virgule)"
    echo "  -w  Seuil WARNING nombre de nouvelles erreurs (défaut: ${WARN_ERREURS})"
    echo "  -c  Seuil CRITICAL nombre de nouvelles erreurs (défaut: ${CRIT_ERREURS})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -i  Réinitialise le cache des erreurs vues"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "k:w:c:t:ih" opt; do
    case "${opt}" in
        k) PATTERNS_IGNORE="${OPTARG}" ;;
        w) WARN_ERREURS="${OPTARG}" ;;
        c) CRIT_ERREURS="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        i) REINIT=1 ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification des droits sur le répertoire de cache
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

# Réinitialisation du cache si demandé
if [[ ${REINIT} -eq 1 ]]; then
    rm -f "${CACHE_FILE}" 2>/dev/null || true
    echo "OK - Cache des erreurs dmesg réinitialisé | nouvelles_erreurs=0;${WARN_ERREURS};${CRIT_ERREURS} oom_events=0"
    exit "${OK}"
fi

# Récupérer les erreurs dmesg actuelles
erreurs_dmesg=$(timeout "${TIMEOUT}" dmesg --level=err,crit,alert,emerg 2>/dev/null)

if [[ $? -ne 0 ]]; then
    # Essayer sans --level (noyaux plus anciens)
    erreurs_dmesg=$(timeout "${TIMEOUT}" dmesg 2>/dev/null | grep -iE "\berr\b|\berror\b|critical|alert|emerg" || true)
fi

# Premier lancement : créer le cache avec l'état actuel
if [[ ! -f "${CACHE_FILE}" ]]; then
    echo "${erreurs_dmesg}" > "${CACHE_FILE}" 2>/dev/null || true
    nb_total=$(echo "${erreurs_dmesg}" | grep -c . || echo "0")
    echo "OK - Initialisation du cache dmesg (${nb_total} erreurs existantes mémorisées) | nouvelles_erreurs=0;${WARN_ERREURS};${CRIT_ERREURS} oom_events=0"
    exit "${OK}"
fi

# Lire le cache précédent
cache_precedent=$(cat "${CACHE_FILE}" 2>/dev/null || echo "")

# Trouver les nouvelles erreurs (présentes maintenant mais pas dans le cache)
nouvelles_erreurs=""
while IFS= read -r ligne; do
    [[ -z "${ligne}" ]] && continue
    if ! grep -qF "${ligne}" "${CACHE_FILE}" 2>/dev/null; then
        nouvelles_erreurs="${nouvelles_erreurs}${ligne}\n"
    fi
done <<< "${erreurs_dmesg}"

# Filtrer les patterns ignorés
if [[ -n "${PATTERNS_IGNORE}" ]]; then
    # Construire le pattern grep à partir de la liste séparée par virgules
    pattern_grep=$(echo "${PATTERNS_IGNORE}" | tr ',' '|')
    nouvelles_filtrees=""
    while IFS= read -r ligne; do
        [[ -z "${ligne}" ]] && continue
        if ! echo "${ligne}" | grep -qiE "${pattern_grep}"; then
            nouvelles_filtrees="${nouvelles_filtrees}${ligne}\n"
        fi
    done < <(printf "%b" "${nouvelles_erreurs}")
    nouvelles_erreurs="${nouvelles_filtrees}"
fi

# Compter les nouvelles erreurs
nb_nouvelles=0
if [[ -n "${nouvelles_erreurs}" ]]; then
    nb_nouvelles=$(printf "%b" "${nouvelles_erreurs}" | grep -c . || echo "0")
fi

# Compter les événements OOM
oom_events=0
if [[ -n "${nouvelles_erreurs}" ]]; then
    oom_events=$(printf "%b" "${nouvelles_erreurs}" | grep -c -iE "out of memory|oom.killer|killed process" || echo "0")
fi

# Mettre à jour le cache avec l'état actuel
echo "${erreurs_dmesg}" > "${CACHE_FILE}" 2>/dev/null || true

# Perfdata
perfdata="nouvelles_erreurs=${nb_nouvelles};${WARN_ERREURS};${CRIT_ERREURS} oom_events=${oom_events}"

# Évaluation des seuils
if [[ ${nb_nouvelles} -ge ${CRIT_ERREURS} ]]; then
    # Extraire le dernier message d'erreur pour le résumé
    dernier=$(printf "%b" "${nouvelles_erreurs}" | tail -1 | cut -c1-80)
    echo "CRITICAL - ${nb_nouvelles} nouvelle(s) erreur(s) kernel dont ${oom_events} OOM. Dernière : ${dernier} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ ${nb_nouvelles} -ge ${WARN_ERREURS} ]]; then
    dernier=$(printf "%b" "${nouvelles_erreurs}" | tail -1 | cut -c1-80)
    echo "WARNING - ${nb_nouvelles} nouvelle(s) erreur(s) kernel. Dernière : ${dernier} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Aucune nouvelle erreur kernel dans dmesg | ${perfdata}"
    exit "${OK}"
fi
