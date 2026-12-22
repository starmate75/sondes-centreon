#!/usr/bin/env bash
# =============================================================================
# NOM         : check_sudoers.sh
# DESCRIPTION : Vérifie l'intégrité du fichier /etc/sudoers et /etc/sudoers.d/
# USAGE       : check_sudoers.sh [-i] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.4
# DATE        : 2026-12-22
# =============================================================================
# sudo-rs (défaut d'Ubuntu depuis 25.10) et sudo classique (sudo.ws) sont tous
# deux pris en charge. Le droit d'exécuter visudo est testé à part (sudo -n -l)
# pour ne pas confondre un refus de droits (UNKNOWN) avec une configuration
# rejetée par visudo (CRITICAL) : sudo-rs refuse par exemple les options qu'il
# ne connaît pas, comme « requiretty ».
# =============================================================================
# CONFIGURATION SUDO (optionnel, pour validation syntaxe complète) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /usr/sbin/visudo -c
#   %monitoring ALL=(root) NOPASSWD: /usr/bin/find /etc/sudoers /etc/sudoers.d -type f -exec /usr/bin/sha256sum {} +
#
#   sudo chmod 440 /etc/sudoers.d/monitoring-plugins-custom
#
#   Sans le premier droit, la syntaxe n'est pas validée. Le second est
#   indispensable : sans lui, le contenu est illisible et la sonde sort en UNKNOWN.
# =============================================================================
# INITIALISATION :
#   Premier lancement : le hash de référence est créé automatiquement et la
#   sonde retourne OK avec un message d'initialisation.
#
#   Pour réinitialiser la référence manuellement :
#     ./check_sudoers.sh -i
#
#   La référence est stockée dans :
#     /var/cache/centreon/sudoers.hash
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser la référence (premier lancement) :
#   ./check_sudoers.sh -i
#
#   Vérification normale :
#   ./check_sudoers.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sudoers.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_sudoers]=/usr/lib/nagios/plugins/check_sudoers.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_sudoers
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Prérequis : sudo configuré via /etc/sudoers.d/monitoring-plugins-custom
#   (voir bloc CONFIGURATION SUDO dans ce script)
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_sudoers : /usr/lib/nagios/plugins/check_sudoers.sh
#   Commande Centreon :
#   check_sudoers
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
CACHE_DIR="/var/cache/centreon"
FICHIER_HASH="${CACHE_DIR}/sudoers.hash"
SUDOERS="/etc/sudoers"
SUDOERS_D="/etc/sudoers.d"

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-i] [-t <timeout>]"
    echo "  -i  Réinitialiser le hash de référence"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "it:h" opt; do
    case "${opt}" in
        i) REINIT=1 ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification que /etc/sudoers existe
if [[ ! -f "${SUDOERS}" ]]; then
    echo "CRITICAL - Le fichier ${SUDOERS} est absent ! | 'statut'=2;1;2;0;2"
    exit "${CRITICAL}"
fi

# Vérification des droits sur le répertoire de cache
if [[ ! -d "${CACHE_DIR}" ]]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${CACHE_DIR}"
        echo "UNKNOWN - Exécuter : sudo mkdir -p ${CACHE_DIR} && sudo chown nagios:monitoring ${CACHE_DIR}"
        exit "${UNKNOWN}"
    }
fi

if [[ ! -w "${CACHE_DIR}" ]]; then
    echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture pour l'utilisateur courant"
    echo "UNKNOWN - Exécuter : sudo chown nagios:monitoring ${CACHE_DIR} && sudo chmod 770 ${CACHE_DIR}"
    exit "${UNKNOWN}"
fi

# Implémentation de sudo en service (lien géré par update-alternatives sur Ubuntu)
case "$(readlink -f /usr/bin/sudo 2>/dev/null)" in
    *cargo*|*sudo-rs*) implementation="sudo-rs" ;;
    "")                implementation="sudo absent" ;;
    *)                 implementation="sudo" ;;
esac

# Vérification de la syntaxe avec visudo (deux niveaux selon droits disponibles)
syntaxe_ok=0
avertissement=""

if [[ -x /usr/sbin/visudo ]]; then
    if sudo -n -l /usr/sbin/visudo -c &>/dev/null; then
        # Droit présent : tout échec de visudo est une configuration rejetée
        resultat_syntaxe=$(timeout "${TIMEOUT}" sudo -n /usr/sbin/visudo -c 2>&1)
        code_visudo=$?
        if [[ "${code_visudo}" -ne 0 ]]; then
            # Seules les lignes d'erreur, sur une ligne (sudo-rs ajoute un extrait et un curseur ^~~)
            erreurs=$(grep -iE 'error|erreur|unknown|invalid|syntax' <<< "${resultat_syntaxe}" | sort -u | head -3 | tr '\n' ' ')
            echo "CRITICAL - Configuration sudoers rejetée par visudo (${implementation}) : ${erreurs:-${resultat_syntaxe}} | 'statut'=2;1;2;0;2"
            exit "${CRITICAL}"
        fi
        syntaxe_ok=1
    elif [[ -r "${SUDOERS}" ]]; then
        # Lecture possible mais syntaxe non vérifiable → hash seulement
        syntaxe_ok=1
        avertissement=" (syntaxe non vérifiée : droit sudo sur /usr/sbin/visudo -c absent)"
    else
        echo "UNKNOWN - Droit sudo absent pour /usr/sbin/visudo -c et /etc/sudoers illisible (${implementation})"
        echo "UNKNOWN - Ajouter dans sudoers : %monitoring ALL=(root) NOPASSWD: /usr/sbin/visudo -c"
        exit "${UNKNOWN}"
    fi
else
    syntaxe_ok=1
    avertissement=" (visudo introuvable, syntaxe non vérifiée)"
fi

# Empreinte de chaque fichier de /etc/sudoers et /etc/sudoers.d/, triée par nom
# en locale C : l'ordre, donc le hash, serait sinon différent entre NRPE et un shell.
# La commande est figée : c'est elle, mot pour mot, que la règle sudo autorise
lister_empreintes() {
    local commande=(/usr/bin/find "${SUDOERS}" "${SUDOERS_D}" -type f -exec /usr/bin/sha256sum "{}" +)
    if [[ "${EUID}" -eq 0 ]]; then
        timeout "${TIMEOUT}" "${commande[@]}" 2>/dev/null | LC_ALL=C sort -k2
    else
        timeout "${TIMEOUT}" sudo -n "${commande[@]}" 2>/dev/null | LC_ALL=C sort -k2
    fi
}

empreintes=$(lister_empreintes)

# Sans l'empreinte de /etc/sudoers, le hash combiné serait celui d'une chaîne
# vide : toujours identique, donc toujours « conforme »
if ! grep -qE "^[0-9a-f]{64} +${SUDOERS}$" <<< "${empreintes}"; then
    echo "UNKNOWN - Contenu de ${SUDOERS} illisible : droit sudo manquant (voir CONFIGURATION SUDO dans la sonde)"
    exit "${UNKNOWN}"
fi

hash_actuel=$(sha256sum <<< "${empreintes}" | awk '{print $1}')

# Mode réinitialisation
if [[ "${REINIT}" -eq 1 ]]; then
    echo "${hash_actuel}" > "${FICHIER_HASH}"
    echo "OK - Hash de référence sudoers mis à jour avec succès${avertissement} | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# Premier lancement : création de la référence
if [[ ! -f "${FICHIER_HASH}" ]]; then
    echo "${hash_actuel}" > "${FICHIER_HASH}"
    echo "OK - Initialisation : hash de référence sudoers créé${avertissement}. Relancer la sonde pour vérifier. | 'statut'=0;1;2;0;2"
    exit "${OK}"
fi

# Lecture du hash de référence
hash_reference=$(cat "${FICHIER_HASH}" 2>/dev/null)
if [[ -z "${hash_reference}" ]]; then
    echo "UNKNOWN - Fichier de référence illisible : ${FICHIER_HASH}"
    exit "${UNKNOWN}"
fi

# Comparaison des hashes
if [[ "${hash_actuel}" != "${hash_reference}" ]]; then
    echo "CRITICAL - Le fichier sudoers a été modifié depuis la dernière référence ! (utilisez -i pour mettre à jour la référence)${avertissement} | 'statut'=2;1;2;0;2"
    exit "${CRITICAL}"
else
    if [[ "${syntaxe_ok}" -eq 1 && -z "${avertissement}" ]]; then
        echo "OK - Intégrité sudoers vérifiée (${implementation}) : aucune modification détectée, syntaxe valide | 'statut'=0;1;2;0;2"
    else
        echo "OK - Intégrité sudoers vérifiée (${implementation}) : aucune modification détectée${avertissement} | 'statut'=0;1;2;0;2"
    fi
    exit "${OK}"
fi
