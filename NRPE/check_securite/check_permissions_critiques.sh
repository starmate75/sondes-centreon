#!/usr/bin/env bash
# =============================================================================
# NOM         : check_permissions_critiques.sh
# DESCRIPTION : Vérifie les permissions sur des fichiers système critiques
# USAGE       : check_permissions_critiques.sh [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec timeout par défaut :
#   ./check_permissions_critiques.sh
#
#   Avec timeout personnalisé :
#   ./check_permissions_critiques.sh -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_permissions_critiques.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_permissions_critiques]=/usr/lib/nagios/plugins/check_permissions_critiques.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_permissions_critiques
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_permissions_critiques : /usr/lib/nagios/plugins/check_permissions_critiques.sh
#   Commande Centreon :
#   check_permissions_critiques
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
declare -a fichiers_extra=()

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-f <chemin:perms_max>] [-t <timeout>]"
    echo "  -f  Fichier supplémentaire à vérifier avec ses permissions max (répétable)"
    echo "      Format : -f /chemin/fichier:permissions_max  (ex: -f /etc/monapp.conf:640)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo ""
    echo "Fichiers vérifiés et permissions attendues :"
    echo "  /etc/passwd         : 644 (max)"
    echo "  /etc/shadow         : 640 ou 000"
    echo "  /etc/sudoers        : 440 (max)"
    echo "  /etc/ssh/sshd_config: 600 (max)"
    echo "  /root/.ssh/         : 700 (exact)"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "f:t:h" opt; do
    case "${opt}" in
        f) fichiers_extra+=("${OPTARG}") ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Fonction : convertir les permissions octales en entier pour comparaison
perms_en_octal() {
    stat -c "%a" "$1" 2>/dev/null
}

# Fonction : vérifier si les permissions sont trop permissives
# Retourne 0 si OK, 1 si trop permissives
verifier_perms_max() {
    local fichier="$1"
    local perms_max="$2"
    local perms_actuelles

    perms_actuelles=$(perms_en_octal "${fichier}")
    [[ -z "${perms_actuelles}" ]] && return 1

    # Comparaison numérique : les permissions actuelles ne doivent pas dépasser le max
    # On utilise une logique de masque : perms & ~max == 0 signifie OK
    local perm_int=$(( 8#${perms_actuelles} ))
    local max_int=$(( 8#${perms_max} ))

    # Vérification bit à bit : chaque bit de perm_actuelle doit être présent dans max
    if (( (perm_int & ~max_int) != 0 )); then
        return 1
    fi
    return 0
}

# Vérification des permissions de /etc/shadow (autorise 640 OU 000)
verifier_shadow() {
    local perms
    perms=$(perms_en_octal "/etc/shadow")
    [[ -z "${perms}" ]] && return 1
    if [[ "${perms}" == "640" ]] || [[ "${perms}" == "0" ]] || [[ "${perms}" == "000" ]]; then
        return 0
    fi
    return 1
}

# Définition des fichiers à vérifier : chemin|permissions_max|description
declare -a verifications=(
    "/etc/passwd|644|/etc/passwd (max 644)"
    "/etc/sudoers|440|/etc/sudoers (max 440)"
    "/etc/ssh/sshd_config|600|/etc/ssh/sshd_config (max 600)"
)

nb_ko=0
nb_ok=0
details_ko=()
details_ok=()

# Vérification de /etc/shadow (cas spécial)
if [[ -f "/etc/shadow" ]]; then
    perms_shadow=$(perms_en_octal "/etc/shadow")
    if verifier_shadow; then
        nb_ok=$(( nb_ok + 1 ))
        details_ok+=("/etc/shadow (${perms_shadow})")
    else
        nb_ko=$(( nb_ko + 1 ))
        details_ko+=("/etc/shadow [permissions: ${perms_shadow}, attendu: 640 ou 000]")
    fi
fi

# Vérification de /root/.ssh/ (permissions exactes 700)
if [[ -d "/root/.ssh" ]]; then
    perms_ssh=$(perms_en_octal "/root/.ssh")
    if [[ "${perms_ssh}" == "700" ]]; then
        nb_ok=$(( nb_ok + 1 ))
        details_ok+=("/root/.ssh (${perms_ssh})")
    else
        nb_ko=$(( nb_ko + 1 ))
        details_ko+=("/root/.ssh [permissions: ${perms_ssh}, attendu: 700 exact]")
    fi
fi

# Vérification des autres fichiers
for entree in "${verifications[@]}"; do
    chemin=$(echo "${entree}" | cut -d'|' -f1)
    perms_max=$(echo "${entree}" | cut -d'|' -f2)
    description=$(echo "${entree}" | cut -d'|' -f3)

    if [[ ! -f "${chemin}" ]]; then
        # Fichier absent : on signale en WARNING
        details_ko+=("${chemin} [ABSENT]")
        nb_ko=$(( nb_ko + 1 ))
        continue
    fi

    perms_actuelles=$(perms_en_octal "${chemin}")
    if verifier_perms_max "${chemin}" "${perms_max}"; then
        nb_ok=$(( nb_ok + 1 ))
        details_ok+=("${description} (${perms_actuelles})")
    else
        nb_ko=$(( nb_ko + 1 ))
        details_ko+=("${description} [permissions: ${perms_actuelles}, max autorisé: ${perms_max}]")
    fi
done

# Vérification des fichiers supplémentaires passés via -f
for entree_extra in "${fichiers_extra[@]}"; do
    chemin_extra=$(echo "${entree_extra}" | cut -d':' -f1)
    perms_max_extra=$(echo "${entree_extra}" | cut -d':' -f2)

    if [[ -z "${chemin_extra}" || -z "${perms_max_extra}" ]]; then
        details_ko+=("Argument -f invalide : '${entree_extra}' (format attendu: /chemin:permissions)")
        nb_ko=$(( nb_ko + 1 ))
        continue
    fi

    if [[ ! -f "${chemin_extra}" ]]; then
        details_ko+=("${chemin_extra} [ABSENT]")
        nb_ko=$(( nb_ko + 1 ))
        continue
    fi

    perms_extra=$(perms_en_octal "${chemin_extra}")
    if verifier_perms_max "${chemin_extra}" "${perms_max_extra}"; then
        nb_ok=$(( nb_ok + 1 ))
        details_ok+=("${chemin_extra} (${perms_extra})")
    else
        nb_ko=$(( nb_ko + 1 ))
        details_ko+=("${chemin_extra} [permissions: ${perms_extra}, max autorisé: ${perms_max_extra}]")
    fi
done

perfdata="'fichiers_ko'=${nb_ko}"

# Évaluation du résultat
if [[ "${nb_ko}" -gt 0 ]]; then
    liste_ko=$(printf '%s, ' "${details_ko[@]}" | sed 's/, $//')
    echo "CRITICAL - ${nb_ko} fichier(s) avec permissions trop permissives : ${liste_ko} | ${perfdata}"
    exit "${CRITICAL}"
else
    echo "OK - Permissions conformes sur ${nb_ok} fichier(s) critique(s) | ${perfdata}"
    exit "${OK}"
fi
