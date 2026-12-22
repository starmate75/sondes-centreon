#!/usr/bin/env bash
# =============================================================================
# NOM         : check_integrite_fichiers.sh
# DESCRIPTION : Vérifie l'intégrité SHA256 d'une liste de fichiers critiques
# USAGE       : check_integrite_fichiers.sh [-f <fichier>] [-i] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# INITIALISATION :
#   Premier lancement sans base de référence : la base est créée automatiquement
#   et la sonde retourne OK avec un message d'initialisation.
#
#   Pour initialiser ou mettre à jour la base de référence :
#     ./check_integrite_fichiers.sh -i
#
#   Pour ajouter/vérifier un fichier spécifique :
#     ./check_integrite_fichiers.sh -f /chemin/vers/fichier
#
#   La base de référence est stockée dans :
#     /var/cache/centreon/file_integrity.db
#
#   Fichiers surveillés par défaut :
#     /etc/passwd /etc/shadow /etc/ssh/sshd_config /etc/sudoers
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser la base de référence (premier lancement) :
#   ./check_integrite_fichiers.sh -i
#
#   Vérification normale :
#   ./check_integrite_fichiers.sh
#
#   Ajouter un fichier spécifique :
#   ./check_integrite_fichiers.sh -f /etc/crontab
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_integrite_fichiers.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_integrite_fichiers]=/usr/lib/nagios/plugins/check_integrite_fichiers.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_integrite_fichiers
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_integrite_fichiers : /usr/lib/nagios/plugins/check_integrite_fichiers.sh
#   Commande Centreon :
#   check_integrite_fichiers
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
REINIT=0
FICHIER_SPECIFIQUE=""
CACHE_DIR="/var/cache/centreon"
BASE_REFERENCE="${CACHE_DIR}/file_integrity.db"

# Fichiers surveillés par défaut
FICHIERS_DEFAUT=(
    "/etc/passwd"
    "/etc/shadow"
    "/etc/ssh/sshd_config"
    "/etc/sudoers"
)

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-f <fichier>] [-i] [-t <timeout>]"
    echo "  -f  Fichier spécifique à ajouter/vérifier"
    echo "  -i  Initialiser/mettre à jour la base de référence"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo ""
    echo "Fichiers surveillés par défaut :"
    for f in "${FICHIERS_DEFAUT[@]}"; do
        echo "  - ${f}"
    done
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "f:it:h" opt; do
    case "${opt}" in
        f) FICHIER_SPECIFIQUE="${OPTARG}" ;;
        i) REINIT=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Construction de la liste finale des fichiers à surveiller
declare -a fichiers_a_surveiller
for f in "${FICHIERS_DEFAUT[@]}"; do
    fichiers_a_surveiller+=("${f}")
done

# Ajout du fichier spécifique si fourni
if [[ -n "${FICHIER_SPECIFIQUE}" ]]; then
    fichiers_a_surveiller+=("${FICHIER_SPECIFIQUE}")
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

# Fonction : calculer le hash d'un fichier
hash_fichier() {
    local chemin="$1"
    if [[ -f "${chemin}" ]]; then
        sha256sum "${chemin}" 2>/dev/null | awk '{print $1}'
    else
        echo "ABSENT"
    fi
}

# Fonction : initialiser/mettre à jour la base de référence
initialiser_base() {
    : > "${BASE_REFERENCE}"
    local nb=0
    for fichier in "${fichiers_a_surveiller[@]}"; do
        local hash
        hash=$(hash_fichier "${fichier}")
        echo "${fichier}|${hash}" >> "${BASE_REFERENCE}"
        nb=$(( nb + 1 ))
    done
    echo "${nb}"
}

# Mode initialisation
if [[ "${REINIT}" -eq 1 ]]; then
    nb=$(initialiser_base)
    echo "OK - Base de référence initialisée avec ${nb} fichier(s)"
    exit "${OK}"
fi

# Premier lancement : création de la base de référence
if [[ ! -f "${BASE_REFERENCE}" ]]; then
    nb=$(initialiser_base)
    echo "OK - Initialisation : base de référence créée avec ${nb} fichier(s). Relancer la sonde pour vérifier."
    exit "${OK}"
fi

# Vérification de l'intégrité
nb_ok=0
nb_modifies=0
details_ko=()

for fichier in "${fichiers_a_surveiller[@]}"; do
    # Recherche du hash de référence dans la base
    hash_ref=$(grep "^${fichier}|" "${BASE_REFERENCE}" 2>/dev/null | cut -d'|' -f2)

    if [[ -z "${hash_ref}" ]]; then
        # Fichier non présent dans la base → on l'ajoute
        hash_actuel=$(hash_fichier "${fichier}")
        echo "${fichier}|${hash_actuel}" >> "${BASE_REFERENCE}"
        nb_ok=$(( nb_ok + 1 ))
        continue
    fi

    # Calcul du hash actuel
    hash_actuel=$(timeout "${TIMEOUT}" bash -c "sha256sum '${fichier}' 2>/dev/null | awk '{print \$1}'" || echo "ERREUR")

    if [[ -z "${hash_actuel}" ]] || [[ "${hash_actuel}" == "ERREUR" ]]; then
        # Fichier devenu inaccessible alors qu'il existait
        if [[ "${hash_ref}" != "ABSENT" ]]; then
            details_ko+=("${fichier} [DISPARU]")
            nb_modifies=$(( nb_modifies + 1 ))
        else
            nb_ok=$(( nb_ok + 1 ))
        fi
        continue
    fi

    if [[ "${hash_actuel}" == "${hash_ref}" ]]; then
        nb_ok=$(( nb_ok + 1 ))
    else
        details_ko+=("${fichier} [MODIFIÉ]")
        nb_modifies=$(( nb_modifies + 1 ))
    fi
done

perfdata="'fichiers_ok'=${nb_ok} 'fichiers_modifies'=${nb_modifies}"

# Évaluation du résultat
if [[ "${nb_modifies}" -gt 0 ]]; then
    liste_ko=$(printf '%s, ' "${details_ko[@]}" | sed 's/, $//')
    echo "CRITICAL - ${nb_modifies} fichier(s) modifié(s) détecté(s) : ${liste_ko} | ${perfdata}"
    exit "${CRITICAL}"
else
    echo "OK - Intégrité vérifiée : ${nb_ok} fichier(s) inchangé(s) | ${perfdata}"
    exit "${OK}"
fi
