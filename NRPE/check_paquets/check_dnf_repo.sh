#!/usr/bin/env bash
# =============================================================================
# NOM         : check_dnf_repo.sh
# DESCRIPTION : Vérifie l'état des dépôts DNF/YUM — détecte les dépôts inaccessibles
# USAGE       : check_dnf_repo.sh [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES    :
#   check_dnf_repo.sh
#   check_dnf_repo.sh -t 60
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des dépôts DNF/YUM :
#   ./check_dnf_repo.sh
#
#   Avec timeout personnalisé :
#   ./check_dnf_repo.sh -t 60
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_dnf_repo.sh -t $_SERVICETIMEOUT$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_dnf_repo]=/usr/lib/nagios/plugins/check_dnf_repo.sh -t $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_dnf_repo -a $_SERVICETIMEOUT$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_dnf_repo : /usr/lib/nagios/plugins/check_dnf_repo.sh -t $ARG1$
#   Commande Centreon :
#   check_dnf_repo!$_SERVICETIMEOUT$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=120

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-t <timeout>]"
    echo "  -t  Timeout en secondes (défaut: 120)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "t:h" opt; do
    case "${opt}" in
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Détection du gestionnaire de paquets ---
outil_pkg=""
if command -v dnf &>/dev/null; then
    outil_pkg="dnf"
elif command -v yum &>/dev/null; then
    outil_pkg="yum"
else
    echo "UNKNOWN - Ni dnf ni yum n'est disponible sur ce système"
    exit "${UNKNOWN}"
fi

# --- Récupération de la liste des dépôts ---
# On interroge uniquement les dépôts activés
sortie_repos=$(timeout "${TIMEOUT}" "${outil_pkg}" repolist enabled 2>&1)
code_retour=$?

if [[ "${code_retour}" -eq 124 ]]; then
    echo "UNKNOWN - Timeout dépassé (${TIMEOUT}s) lors de l'exécution de '${outil_pkg} repolist'"
    exit "${UNKNOWN}"
fi

if [[ "${code_retour}" -ne 0 ]]; then
    echo "CRITICAL - Erreur lors de l'exécution de '${outil_pkg} repolist' : ${sortie_repos}" | head -c 200
    exit "${CRITICAL}"
fi

# --- Comptage des dépôts OK ---
# La sortie de 'dnf repolist' contient un en-tête et une ligne par dépôt activé
# On filtre les lignes qui ressemblent à des entrées de dépôt (commencent par un id)
repos_ok=$(echo "${sortie_repos}" | grep -v '^Repo\|^$\|^Last\|^repo id' | grep -c '.' 2>/dev/null || echo "0")

if [[ "${repos_ok}" -eq 0 ]]; then
    echo "WARNING - Aucun dépôt activé trouvé | 'repos_ok'=0 'repos_ko'=0"
    exit "${WARNING}"
fi

# --- Vérification approfondie de l'accessibilité des dépôts ---
# On tente un 'check-update' sans vraiment télécharger, juste pour tester la connectivité
# L'option --refresh force la vérification du cache
repos_ko=0
repos_ko_liste=()

# Récupération de la liste des IDs de dépôts
while IFS= read -r ligne; do
    # Extraction de l'ID du dépôt (premier champ)
    repo_id=$(echo "${ligne}" | awk '{print $1}')
    [[ -z "${repo_id}" ]] && continue
    [[ "${repo_id}" =~ ^(repo|Repo|Last|$) ]] && continue

    # Test d'accessibilité du dépôt spécifique
    sortie_test=$(timeout "${TIMEOUT}" "${outil_pkg}" repoinfo --repo="${repo_id}" 2>&1)
    code_test=$?

    if [[ "${code_test}" -ne 0 ]] || echo "${sortie_test}" | grep -qi 'error\|cannot\|failed\|unreachable'; then
        repos_ko=$(( repos_ko + 1 ))
        repos_ko_liste+=("${repo_id}")
    fi
done < <(echo "${sortie_repos}" | grep -v '^Repo\|^$\|^Last\|^repo id')

repos_ok=$(( repos_ok - repos_ko ))

# --- Perfdata ---
perfdata="'repos_ok'=${repos_ok} 'repos_ko'=${repos_ko}"

# --- Évaluation du résultat ---
if [[ "${repos_ko}" -gt 0 ]]; then
    liste_ko=$(IFS=', '; echo "${repos_ko_liste[*]}")
    echo "CRITICAL - ${repos_ko} dépôt(s) inaccessible(s) : ${liste_ko} | ${perfdata}"
    exit "${CRITICAL}"
else
    echo "OK - ${repos_ok} dépôt(s) activé(s) et accessible(s) | ${perfdata}"
    exit "${OK}"
fi
