#!/usr/bin/env bash
# =============================================================================
# NOM         : check_erreurs_interface.sh
# DESCRIPTION : Vérifie le taux d'erreurs et de paquets perdus sur une interface réseau
# USAGE       : check_erreurs_interface.sh -i <interface> [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des erreurs sur eth0 :
#   ./check_erreurs_interface.sh -i eth0
#
#   Avec seuils personnalisés :
#   ./check_erreurs_interface.sh -i ens3 -w 5 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_erreurs_interface.sh -i $_SERVICEIFACE$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_erreurs_interface]=/usr/lib/nagios/plugins/check_erreurs_interface.sh -i $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_erreurs_interface -a $_SERVICEIFACE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_erreurs_interface : /usr/lib/nagios/plugins/check_erreurs_interface.sh -i $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_erreurs_interface!$_SERVICEIFACE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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

# --- Codes de retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
WARN=10
CRIT=100
interface=""
repertoire_cache="/var/cache/centreon"

# --- Affichage de l'aide ---
afficher_aide() {
    echo "Usage: $(basename "$0") -i <interface> [-w <warn_err/s>] [-c <crit_err/s>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -i  Interface réseau obligatoire (ex: eth0, ens3)"
    echo "  -w  Seuil warning en erreurs/s  (défaut: ${WARN})"
    echo "  -c  Seuil critical en erreurs/s (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes         (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
}

# --- Lecture des arguments ---
while getopts "i:w:c:t:h" opt; do
    case "${opt}" in
        i) interface="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) afficher_aide; exit ${UNKNOWN} ;;
        *) echo "UNKNOWN - Option invalide"; afficher_aide; exit ${UNKNOWN} ;;
    esac
done

# --- Vérification des paramètres obligatoires ---
if [[ -z "${interface}" ]]; then
    echo "UNKNOWN - Interface manquante (-i)"
    exit ${UNKNOWN}
fi

# --- Vérification que l'interface existe dans /sys/class/net/ ---
if [[ ! -d "/sys/class/net/${interface}" ]]; then
    echo "UNKNOWN - Interface '${interface}' introuvable dans /sys/class/net/"
    exit ${UNKNOWN}
fi

# --- Chemins des fichiers de statistiques ---
chemin_rx_errors="/sys/class/net/${interface}/statistics/rx_errors"
chemin_tx_errors="/sys/class/net/${interface}/statistics/tx_errors"
chemin_rx_dropped="/sys/class/net/${interface}/statistics/rx_dropped"
chemin_tx_dropped="/sys/class/net/${interface}/statistics/tx_dropped"

# --- Vérification de l'accessibilité des fichiers de stats ---
for fichier in "${chemin_rx_errors}" "${chemin_tx_errors}" "${chemin_rx_dropped}" "${chemin_tx_dropped}"; do
    if [[ ! -r "${fichier}" ]]; then
        echo "UNKNOWN - Fichier de statistiques illisible : ${fichier}"
        exit ${UNKNOWN}
    fi
done

# --- Lecture des valeurs courantes ---
horodatage_actuel=$(date +%s)
rx_errors_actuel=$(cat "${chemin_rx_errors}")
tx_errors_actuel=$(cat "${chemin_tx_errors}")
rx_dropped_actuel=$(cat "${chemin_rx_dropped}")
tx_dropped_actuel=$(cat "${chemin_tx_dropped}")

# --- Vérification des droits sur le répertoire de cache ---
if [[ ! -d "${repertoire_cache}" ]]; then
    mkdir -p "${repertoire_cache}" 2>/dev/null || \
    sudo mkdir -p "${repertoire_cache}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${repertoire_cache} (même avec sudo)"
        exit "${UNKNOWN}"
    }
    sudo chown "$(whoami):$(whoami)" "${repertoire_cache}" 2>/dev/null || true
fi

if [[ ! -w "${repertoire_cache}" ]]; then
    sudo chown "$(whoami):$(whoami)" "${repertoire_cache}" 2>/dev/null || {
        echo "UNKNOWN - Répertoire ${repertoire_cache} non accessible en écriture"
        exit "${UNKNOWN}"
    }
fi

fichier_cache="${repertoire_cache}/neterr_${interface}.cache"

if [[ ! -f "${fichier_cache}" ]]; then
    # Pas de cache : initialisation et sortie OK
    echo "${horodatage_actuel} ${rx_errors_actuel} ${tx_errors_actuel} ${rx_dropped_actuel} ${tx_dropped_actuel}" > "${fichier_cache}"
    echo "OK - Initialisation du cache pour ${interface} | rx_err_s=0;${WARN};${CRIT} tx_err_s=0;${WARN};${CRIT} rx_drop_s=0 tx_drop_s=0"
    exit ${OK}
fi

# --- Lecture du cache précédent ---
read -r horodatage_precedent rx_errors_precedent tx_errors_precedent rx_dropped_precedent tx_dropped_precedent < "${fichier_cache}"

# --- Mise à jour du cache avec les valeurs actuelles ---
echo "${horodatage_actuel} ${rx_errors_actuel} ${tx_errors_actuel} ${rx_dropped_actuel} ${tx_dropped_actuel}" > "${fichier_cache}"

# --- Calcul de l'intervalle de temps ---
delta_temps=$(( horodatage_actuel - horodatage_precedent ))

if [[ "${delta_temps}" -le 0 ]]; then
    echo "UNKNOWN - Intervalle de temps invalide (${delta_temps}s), réinitialisation du cache"
    echo "${horodatage_actuel} ${rx_errors_actuel} ${tx_errors_actuel} ${rx_dropped_actuel} ${tx_dropped_actuel}" > "${fichier_cache}"
    exit ${UNKNOWN}
fi

# --- Calcul des deltas ---
delta_rx_errors=$(( rx_errors_actuel - rx_errors_precedent ))
delta_tx_errors=$(( tx_errors_actuel - tx_errors_precedent ))
delta_rx_dropped=$(( rx_dropped_actuel - rx_dropped_precedent ))
delta_tx_dropped=$(( tx_dropped_actuel - tx_dropped_precedent ))

# Gestion du dépassement de compteur (valeur négative)
if [[ "${delta_rx_errors}" -lt 0 ]]; then delta_rx_errors=0; fi
if [[ "${delta_tx_errors}" -lt 0 ]]; then delta_tx_errors=0; fi
if [[ "${delta_rx_dropped}" -lt 0 ]]; then delta_rx_dropped=0; fi
if [[ "${delta_tx_dropped}" -lt 0 ]]; then delta_tx_dropped=0; fi

# --- Calcul des taux par seconde ---
rx_err_s=$(( delta_rx_errors / delta_temps ))
tx_err_s=$(( delta_tx_errors / delta_temps ))
rx_drop_s=$(( delta_rx_dropped / delta_temps ))
tx_drop_s=$(( delta_tx_dropped / delta_temps ))

# --- Construction des perfdata ---
perfdata="rx_err_s=${rx_err_s};${WARN};${CRIT} tx_err_s=${tx_err_s};${WARN};${CRIT} rx_drop_s=${rx_drop_s} tx_drop_s=${tx_drop_s}"

# --- Évaluation des seuils : on prend le pire des taux d'erreur RX/TX ---
taux_max=${rx_err_s}
if [[ "${tx_err_s}" -gt "${taux_max}" ]]; then
    taux_max=${tx_err_s}
fi

if [[ "${taux_max}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Interface ${interface} : RX_err=${rx_err_s}/s TX_err=${tx_err_s}/s RX_drop=${rx_drop_s}/s TX_drop=${tx_drop_s}/s | ${perfdata}"
    exit ${CRITICAL}
elif [[ "${taux_max}" -ge "${WARN}" ]]; then
    echo "WARNING - Interface ${interface} : RX_err=${rx_err_s}/s TX_err=${tx_err_s}/s RX_drop=${rx_drop_s}/s TX_drop=${tx_drop_s}/s | ${perfdata}"
    exit ${WARNING}
else
    echo "OK - Interface ${interface} : RX_err=${rx_err_s}/s TX_err=${tx_err_s}/s RX_drop=${rx_drop_s}/s TX_drop=${tx_drop_s}/s | ${perfdata}"
    exit ${OK}
fi
