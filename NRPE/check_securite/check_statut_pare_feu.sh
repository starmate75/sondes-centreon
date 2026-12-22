#!/usr/bin/env bash
# =============================================================================
# NOM         : check_statut_pare_feu.sh
# DESCRIPTION : Vérifie que le pare-feu est actif et que des règles DROP/REJECT sont présentes
# USAGE       : check_statut_pare_feu.sh [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de l'état du pare-feu :
#   ./check_statut_pare_feu.sh
#
#   Avec timeout personnalisé :
#   ./check_statut_pare_feu.sh -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_statut_pare_feu.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_statut_pare_feu]=/usr/lib/nagios/plugins/check_statut_pare_feu.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_statut_pare_feu
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_statut_pare_feu : /usr/lib/nagios/plugins/check_statut_pare_feu.sh
#   Commande Centreon :
#   check_statut_pare_feu
#
# =============================================================================
# CONFIGURATION SUDO (requis pour lire les règles nftables/iptables sans root) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /usr/sbin/nft
#   %monitoring ALL=(root) NOPASSWD: /sbin/iptables
#   %monitoring ALL=(root) NOPASSWD: /usr/sbin/ufw status verbose
#
#   sudo chmod 440 /etc/sudoers.d/monitoring-plugins-custom
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=10

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-t <timeout>]"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo ""
    echo "Détecte automatiquement : nftables, iptables, ufw"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "t:h" opt; do
    case "${opt}" in
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

PATH="${PATH}:/usr/sbin:/sbin"
regles_drop=0
regles_accept=0
inactifs=""
illisibles=""

# Exécute une commande de lecture, puis la retente par sudo si elle est refusée
lire() {
    LC_ALL=C timeout "${TIMEOUT}" "$@" 2>/dev/null || LC_ALL=C timeout "${TIMEOUT}" sudo -n "$@" 2>/dev/null
}

# Chaque fonction renvoie 0 si le pare-feu porte des règles. Sinon elle le range
# dans « inactifs » (lu, mais vide) ou « illisibles » (droits manquants)

# ---- nftables ----
verifier_nftables() {
    command -v nft &>/dev/null || return 1
    local sortie
    sortie=$(lire nft list ruleset) || { illisibles+="nftables "; return 1; }
    [[ -z "${sortie}" ]] && { inactifs+="nftables "; return 1; }
    regles_drop=$(grep -ciE '\b(drop|reject)\b' <<< "${sortie}")
    regles_accept=$(grep -ciE '\baccept\b' <<< "${sortie}")
    pare_feu_detecte="nftables"
}

# ---- ufw ----
verifier_ufw() {
    command -v ufw &>/dev/null || return 1
    local sortie
    sortie=$(lire ufw status verbose) || { illisibles+="ufw "; return 1; }
    grep -qiE '^status: *active' <<< "${sortie}" || { inactifs+="ufw "; return 1; }
    regles_drop=$(grep -ciE '\b(deny|reject)\b' <<< "${sortie}")
    regles_accept=$(grep -ciE '\ballow\b' <<< "${sortie}")
    pare_feu_detecte="ufw"
}

# ---- iptables ----
verifier_iptables() {
    command -v iptables &>/dev/null || return 1
    local sortie
    sortie=$(lire iptables -L -n) || { illisibles+="iptables "; return 1; }
    regles_drop=$(grep -cE '^(DROP|REJECT) |^Chain .*policy DROP' <<< "${sortie}")
    regles_accept=$(grep -cE '^ACCEPT ' <<< "${sortie}")
    if (( regles_drop + regles_accept == 0 )); then
        inactifs+="iptables "
        return 1
    fi
    pare_feu_detecte="iptables"
}

pare_feu_detecte=""
verifier_nftables || verifier_ufw || verifier_iptables

if [[ -z "${pare_feu_detecte}" ]]; then
    if [[ -n "${illisibles}" ]]; then
        echo "UNKNOWN - Règles illisibles par $(id -un) : ${illisibles% } (voir CONFIGURATION SUDO dans la sonde)"
        exit "${UNKNOWN}"
    fi
    if [[ -n "${inactifs}" ]]; then
        echo "CRITICAL - Pare-feu présent mais INACTIF, aucune règle chargée : ${inactifs% } | 'regles_drop'=0 'regles_accept'=0"
        exit "${CRITICAL}"
    fi
    echo "CRITICAL - Aucun pare-feu détecté sur ce système (nftables, ufw, iptables absents)"
    exit "${CRITICAL}"
fi

perfdata="'regles_drop'=${regles_drop} 'regles_accept'=${regles_accept}"

# Évaluation du statut
if [[ "${regles_drop}" -eq 0 ]]; then
    echo "WARNING - Pare-feu ${pare_feu_detecte} actif mais aucune règle DROP/REJECT trouvée (${regles_accept} règle(s) ACCEPT) | ${perfdata}"
    exit "${WARNING}"
fi

echo "OK - Pare-feu ${pare_feu_detecte} actif avec ${regles_drop} règle(s) DROP/REJECT et ${regles_accept} règle(s) ACCEPT | ${perfdata}"
exit "${OK}"
