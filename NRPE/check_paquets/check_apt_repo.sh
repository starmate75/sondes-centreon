#!/usr/bin/env bash
# =============================================================================
# NOM         : check_apt_repo.sh
# DESCRIPTION : Vérifie l'état des dépôts APT via l'âge du cache local
# USAGE       : check_apt_repo.sh [-w <heures>] [-c <heures>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES    :
#   check_apt_repo.sh
#   check_apt_repo.sh -w 24 -c 72
#   check_apt_repo.sh -w 12 -c 48 -t 15
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (24h / 72h) :
#   ./check_apt_repo.sh
#
#   Avec seuils personnalisés :
#   ./check_apt_repo.sh -w 24 -c 72 -t 30
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_apt_repo.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_apt_repo]=/usr/lib/nagios/plugins/check_apt_repo.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_apt_repo -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_apt_repo : /usr/lib/nagios/plugins/check_apt_repo.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_apt_repo!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Répertoire du cache APT ---
readonly CACHE_APT="/var/lib/apt/lists"

# --- Valeurs par défaut ---
TIMEOUT=30
seuil_warning=24
seuil_critical=72

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-w <heures>] [-c <heures>] [-t <timeout>]"
    echo "  -w  Seuil WARNING en heures (défaut: 24)"
    echo "  -c  Seuil CRITICAL en heures (défaut: 72)"
    echo "  -t  Timeout en secondes (défaut: 30)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "w:c:t:h" opt; do
    case "${opt}" in
        w) seuil_warning="${OPTARG}" ;;
        c) seuil_critical="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Validation des seuils ---
if ! [[ "${seuil_warning}" =~ ^[0-9]+$ ]] || ! [[ "${seuil_critical}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Les seuils doivent être des entiers positifs"
    exit "${UNKNOWN}"
fi

if [[ "${seuil_warning}" -ge "${seuil_critical}" ]]; then
    echo "UNKNOWN - Le seuil WARNING (${seuil_warning}h) doit être inférieur au seuil CRITICAL (${seuil_critical}h)"
    exit "${UNKNOWN}"
fi

# --- Vérification de l'existence du répertoire cache APT ---
if [[ ! -d "${CACHE_APT}" ]]; then
    echo "UNKNOWN - Répertoire cache APT introuvable : ${CACHE_APT}"
    exit "${UNKNOWN}"
fi

# --- Détermination de l'âge du cache APT ---
# On cherche le fichier le plus récent dans /var/lib/apt/lists/
# (les fichiers *_Packages ou *_Release sont mis à jour lors d'un apt-get update)
fichier_recent=$(find "${CACHE_APT}" -maxdepth 1 -type f -name "*_InRelease" -o -name "*_Release" 2>/dev/null \
    | xargs ls -t 2>/dev/null \
    | head -1)

# Si aucun fichier InRelease/Release, tenter avec les fichiers Packages
if [[ -z "${fichier_recent}" ]]; then
    fichier_recent=$(find "${CACHE_APT}" -maxdepth 1 -type f -name "*_Packages" 2>/dev/null \
        | xargs ls -t 2>/dev/null \
        | head -1)
fi

# Si toujours rien, le cache est probablement vide (apt update jamais lancé)
if [[ -z "${fichier_recent}" ]]; then
    echo "CRITICAL - Cache APT vide — aucun fichier de liste trouvé dans ${CACHE_APT}. Exécuter 'apt-get update' | 'age_cache_h'=99999;${seuil_warning};${seuil_critical};0;"
    exit "${CRITICAL}"
fi

# Timestamp de dernière modification en secondes depuis epoch
ts_fichier=$(stat -c '%Y' "${fichier_recent}" 2>/dev/null)
ts_maintenant=$(date +%s)

if [[ -z "${ts_fichier}" ]]; then
    echo "UNKNOWN - Impossible de récupérer la date de modification de ${fichier_recent}"
    exit "${UNKNOWN}"
fi

# Calcul de l'âge en secondes, puis en heures
age_secondes=$(( ts_maintenant - ts_fichier ))
age_heures=$(( age_secondes / 3600 ))
age_minutes=$(( (age_secondes % 3600) / 60 ))

# --- Perfdata ---
perfdata="'age_cache_h'=${age_heures};${seuil_warning};${seuil_critical};0;"

# --- Évaluation des seuils ---
msg_age="Âge du cache APT : ${age_heures}h${age_minutes}min"

if [[ "${age_heures}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - ${msg_age} (>= seuil critique ${seuil_critical}h) — Exécuter 'apt-get update' | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${age_heures}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - ${msg_age} (>= seuil warning ${seuil_warning}h) — Penser à lancer 'apt-get update' | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - ${msg_age} | ${perfdata}"
    exit "${OK}"
fi
