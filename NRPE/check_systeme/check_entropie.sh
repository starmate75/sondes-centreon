#!/usr/bin/env bash
# =============================================================================
# NOM         : check_entropie.sh
# DESCRIPTION : Vérifie le niveau d'entropie disponible pour les opérations
#               cryptographiques. Sur Linux >= 5.18, le pool d'entropie est
#               fusionné (CRNG — Cryptographically secure RNG) : entropy_avail
#               retourne toujours 256 bits, ce qui est NORMAL et attendu.
#               La sonde adapte son comportement selon la version du noyau.
# USAGE       : check_entropie.sh [-w <warn_bits>] [-c <crit_bits>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-05-19
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=128, crit=64 bits) :
#   ./check_entropie.sh
#
#   Avec seuils plus stricts (noyau < 5.18 uniquement) :
#   ./check_entropie.sh -w 1000 -c 500
#
#   Note : Sur noyau >= 5.18, les seuils -w et -c sont ignorés (CRNG actif).
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_entropie.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_entropie]=/usr/lib/nagios/plugins/check_entropie.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_entropie -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_entropie : /usr/lib/nagios/plugins/check_entropie.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_entropie!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut (en bits)
WARN_BITS=500
CRIT_BITS=200

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-w <warn_bits>] [-c <crit_bits>]"
    echo "  -w  Seuil WARNING bits d'entropie disponibles (défaut: ${WARN_BITS})"
    echo "  -c  Seuil CRITICAL bits d'entropie disponibles (défaut: ${CRIT_BITS})"
    echo "  -h  Affiche cette aide"
    echo ""
    echo "Note : Sur noyau >= 5.18 (CRNG), les seuils sont ignorés — valeur fixe normale."
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "w:c:h" opt; do
    case "${opt}" in
        w) WARN_BITS="${OPTARG}" ;;
        c) CRIT_BITS="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Vérifier la cohérence des seuils (utile seulement sur noyau < 5.18)
if [[ ${WARN_BITS} -le ${CRIT_BITS} ]]; then
    echo "UNKNOWN - Le seuil WARNING (${WARN_BITS}) doit être supérieur au seuil CRITICAL (${CRIT_BITS})"
    exit "${UNKNOWN}"
fi

# Détection de la version du noyau
kernel_version=$(uname -r | grep -oE '^[0-9]+\.[0-9]+')
version_majeure=$(echo "${kernel_version}" | cut -d. -f1)
version_mineure=$(echo "${kernel_version}" | cut -d. -f2)

# Vérification du fichier d'entropie
FICHIER_ENTROPIE="/proc/sys/kernel/random/entropy_avail"
if [[ ! -f "${FICHIER_ENTROPIE}" ]]; then
    echo "UNKNOWN - Fichier d'entropie introuvable : ${FICHIER_ENTROPIE}"
    exit "${UNKNOWN}"
fi

entropie=$(cat "${FICHIER_ENTROPIE}" 2>/dev/null)
if [[ -z "${entropie}" ]] || ! [[ "${entropie}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Impossible de lire l'entropie depuis ${FICHIER_ENTROPIE}"
    exit "${UNKNOWN}"
fi

# Sur noyau >= 5.18 : pool CRNG fusionné, valeur fixe de 256 bits — comportement normal
crng_actif=0
if [[ "${version_majeure}" -gt 5 ]] || \
   [[ "${version_majeure}" -eq 5 && "${version_mineure}" -ge 18 ]]; then
    crng_actif=1
fi

if [[ "${crng_actif}" -eq 1 ]]; then
    perfdata="'entropie_bits'=256;;;;"
    echo "OK - Noyau ${kernel_version} (>= 5.18) : gestion entropie CRNG, valeur fixe normale (${entropie} bits) | ${perfdata}"
    exit "${OK}"
fi

# Noyau < 5.18 : logique classique avec seuils
pool_size_fichier="/proc/sys/kernel/random/poolsize"
pool_size=4096
if [[ -f "${pool_size_fichier}" ]]; then
    pool_size=$(cat "${pool_size_fichier}" 2>/dev/null || echo "4096")
fi

if [[ ${pool_size} -gt 0 ]]; then
    remplissage_pct=$(( (entropie * 100) / pool_size ))
else
    remplissage_pct=0
fi

perfdata="'entropie_bits'=${entropie};${WARN_BITS};${CRIT_BITS};0;${pool_size}"

if [[ ${entropie} -lt ${CRIT_BITS} ]]; then
    echo "CRITICAL - Entropie critique : ${entropie} bits disponibles (${remplissage_pct}% du pool) - Risque cryptographique ! | ${perfdata}"
    exit "${CRITICAL}"
elif [[ ${entropie} -lt ${WARN_BITS} ]]; then
    echo "WARNING - Entropie faible : ${entropie} bits disponibles (${remplissage_pct}% du pool) | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Entropie suffisante : ${entropie} bits disponibles (${remplissage_pct}% du pool) | ${perfdata}"
    exit "${OK}"
fi
