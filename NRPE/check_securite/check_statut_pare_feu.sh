#!/usr/bin/env bash
# =============================================================================
# NOM         : check_statut_pare_feu.sh
# DESCRIPTION : Vérifie que le pare-feu est actif et que des règles DROP/REJECT sont présentes
# USAGE       : check_statut_pare_feu.sh [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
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
#   %monitoring ALL=(root) NOPASSWD: /sbin/iptables-save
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

pare_feu_detecte=""
pare_feu_actif=0
regles_drop=0
regles_accept=0
details=""

# ---- Détection et vérification de nftables ----
verifier_nftables() {
    command -v nft &>/dev/null || return 1

    # Vérification que le service est actif
    if systemctl is-active --quiet nftables 2>/dev/null; then
        pare_feu_actif=1
    else
        # Vérifier quand même si des règles sont chargées (avec fallback sudo)
        local nb_tables
        nb_tables=$(timeout "${TIMEOUT}" nft list tables 2>/dev/null | wc -l || echo "0")
        if [[ "${nb_tables}" -eq 0 ]]; then
            nb_tables=$(timeout "${TIMEOUT}" sudo nft list tables 2>/dev/null | wc -l || echo "0")
        fi
        [[ "${nb_tables}" -gt 0 ]] && pare_feu_actif=1
    fi

    [[ "${pare_feu_actif}" -eq 0 ]] && return 0

    # Comptage des règles DROP/REJECT et ACCEPT (avec fallback sudo)
    local sortie_regles
    sortie_regles=$(timeout "${TIMEOUT}" nft list ruleset 2>/dev/null || true)
    if [[ -z "${sortie_regles}" ]]; then
        sortie_regles=$(timeout "${TIMEOUT}" sudo nft list ruleset 2>/dev/null || true)
    fi
    regles_drop=$(echo "${sortie_regles}" | grep -ciE '\b(drop|reject)\b' || echo "0")
    regles_accept=$(echo "${sortie_regles}" | grep -ciE '\baccept\b' || echo "0")
    details="nftables"
    pare_feu_detecte="nftables"
    return 0
}

# ---- Détection et vérification de ufw ----
verifier_ufw() {
    command -v ufw &>/dev/null || return 1

    local statut_ufw
    statut_ufw=$(timeout "${TIMEOUT}" ufw status 2>/dev/null | head -1 || true)

    if echo "${statut_ufw}" | grep -qi "active"; then
        pare_feu_actif=1
        local regles_ufw
        regles_ufw=$(timeout "${TIMEOUT}" ufw status verbose 2>/dev/null || true)
        regles_drop=$(echo "${regles_ufw}" | grep -ciE '\bDENY\b|\bREJECT\b' || echo "0")
        regles_accept=$(echo "${regles_ufw}" | grep -ciE '\bALLOW\b' || echo "0")
        details="ufw"
        pare_feu_detecte="ufw"
    else
        pare_feu_detecte="ufw"
    fi
    return 0
}

# ---- Détection et vérification de iptables ----
verifier_iptables() {
    command -v iptables &>/dev/null || return 1

    local sortie_iptables
    sortie_iptables=$(timeout "${TIMEOUT}" iptables -L -n 2>/dev/null || true)
    # Fallback sudo si iptables échoue sans root
    if [[ -z "${sortie_iptables}" ]]; then
        sortie_iptables=$(timeout "${TIMEOUT}" sudo iptables -L -n 2>/dev/null || true)
    fi

    if [[ -n "${sortie_iptables}" ]]; then
        # iptables est fonctionnel
        local nb_regles
        nb_regles=$(echo "${sortie_iptables}" | grep -cv '^Chain\|^target\|^$' || echo "0")

        if [[ "${nb_regles}" -gt 0 ]]; then
            pare_feu_actif=1
        else
            # Vérification service iptables
            if systemctl is-active --quiet iptables 2>/dev/null || systemctl is-active --quiet netfilter-persistent 2>/dev/null; then
                pare_feu_actif=1
            fi
        fi

        regles_drop=$(echo "${sortie_iptables}" | grep -ciE '^DROP\|^REJECT' || echo "0")
        regles_accept=$(echo "${sortie_iptables}" | grep -ciE '^ACCEPT' || echo "0")
        details="iptables"
        pare_feu_detecte="iptables"
    fi
    return 0
}

# Détection automatique (ordre de priorité)
if ! verifier_nftables; then
    if ! verifier_ufw; then
        verifier_iptables || true
    fi
fi

# Si aucun pare-feu détecté
if [[ -z "${pare_feu_detecte}" ]]; then
    echo "CRITICAL - Aucun pare-feu détecté sur ce système (nftables, ufw, iptables absents)"
    exit "${CRITICAL}"
fi

perfdata="'regles_drop'=${regles_drop} 'regles_accept'=${regles_accept}"

# Évaluation du statut
if [[ "${pare_feu_actif}" -eq 0 ]]; then
    echo "CRITICAL - Pare-feu ${pare_feu_detecte} détecté mais INACTIF | ${perfdata}"
    exit "${CRITICAL}"
fi

if [[ "${regles_drop}" -eq 0 ]]; then
    echo "WARNING - Pare-feu ${pare_feu_detecte} actif mais aucune règle DROP/REJECT trouvée (${regles_accept} règle(s) ACCEPT) | ${perfdata}"
    exit "${WARNING}"
fi

echo "OK - Pare-feu ${pare_feu_detecte} actif avec ${regles_drop} règle(s) DROP/REJECT et ${regles_accept} règle(s) ACCEPT | ${perfdata}"
exit "${OK}"
