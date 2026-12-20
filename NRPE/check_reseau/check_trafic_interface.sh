#!/usr/bin/env bash
# =============================================================================
# NOM         : check_trafic_interface.sh
# DESCRIPTION : Vérifie le débit d'une interface réseau en Mbit/s
# USAGE       : check_trafic_interface.sh -i <interface> [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification du trafic sur eth0 :
#   ./check_trafic_interface.sh -i eth0
#
#   Avec seuils personnalisés (Mbit/s) :
#   ./check_trafic_interface.sh -i ens3 -w 700 -c 900
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_trafic_interface.sh -i $_SERVICEIFACE$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_trafic_interface]=/usr/lib/nagios/plugins/check_trafic_interface.sh -i $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_trafic_interface -a $_SERVICEIFACE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_trafic_interface : /usr/lib/nagios/plugins/check_trafic_interface.sh -i $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_trafic_interface!$_SERVICEIFACE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
WARN=800
CRIT=950
interface=""
repertoire_cache="/var/cache/centreon"

# --- Affichage de l'aide ---
afficher_aide() {
    echo "Usage: $(basename "$0") -i <interface> [-w <warn_mbps>] [-c <crit_mbps>] [-t <timeout>]"
    echo ""
    echo "Options :"
    echo "  -i  Interface réseau obligatoire (ex: eth0, ens3)"
    echo "  -w  Seuil warning en Mbit/s  (défaut: ${WARN})"
    echo "  -c  Seuil critical en Mbit/s (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes      (défaut: ${TIMEOUT})"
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
chemin_rx_bytes="/sys/class/net/${interface}/statistics/rx_bytes"
chemin_tx_bytes="/sys/class/net/${interface}/statistics/tx_bytes"
chemin_rx_errors="/sys/class/net/${interface}/statistics/rx_errors"
chemin_tx_errors="/sys/class/net/${interface}/statistics/tx_errors"

# --- Vérification de l'accessibilité des fichiers de stats ---
for fichier in "${chemin_rx_bytes}" "${chemin_tx_bytes}" "${chemin_rx_errors}" "${chemin_tx_errors}"; do
    if [[ ! -r "${fichier}" ]]; then
        echo "UNKNOWN - Fichier de statistiques illisible : ${fichier}"
        exit ${UNKNOWN}
    fi
done

# --- Lecture des valeurs courantes ---
horodatage_actuel=$(date +%s)
rx_bytes_actuel=$(cat "${chemin_rx_bytes}")
tx_bytes_actuel=$(cat "${chemin_tx_bytes}")
rx_errors_actuel=$(cat "${chemin_rx_errors}")
tx_errors_actuel=$(cat "${chemin_tx_errors}")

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

fichier_cache="${repertoire_cache}/netif_${interface}.cache"

if [[ ! -f "${fichier_cache}" ]]; then
    # Pas de cache : initialisation et sortie OK
    echo "${horodatage_actuel} ${rx_bytes_actuel} ${tx_bytes_actuel} ${rx_errors_actuel} ${tx_errors_actuel}" > "${fichier_cache}"
    echo "OK - Initialisation du cache pour ${interface} | rx_mbps=0;${WARN};${CRIT} tx_mbps=0;${WARN};${CRIT} rx_errors=0 tx_errors=0"
    exit ${OK}
fi

# --- Lecture du cache précédent ---
read -r horodatage_precedent rx_bytes_precedent tx_bytes_precedent rx_errors_precedent tx_errors_precedent < "${fichier_cache}"

# --- Mise à jour du cache avec les valeurs actuelles ---
echo "${horodatage_actuel} ${rx_bytes_actuel} ${tx_bytes_actuel} ${rx_errors_actuel} ${tx_errors_actuel}" > "${fichier_cache}"

# --- Calcul de l'intervalle de temps ---
delta_temps=$(( horodatage_actuel - horodatage_precedent ))

if [[ "${delta_temps}" -le 0 ]]; then
    echo "UNKNOWN - Intervalle de temps invalide (${delta_temps}s), réinitialisation du cache"
    echo "${horodatage_actuel} ${rx_bytes_actuel} ${tx_bytes_actuel} ${rx_errors_actuel} ${tx_errors_actuel}" > "${fichier_cache}"
    exit ${UNKNOWN}
fi

# --- Calcul des deltas (gestion du compteur qui repart à 0) ---
delta_rx_bytes=$(( rx_bytes_actuel - rx_bytes_precedent ))
delta_tx_bytes=$(( tx_bytes_actuel - tx_bytes_precedent ))
delta_rx_errors=$(( rx_errors_actuel - rx_errors_precedent ))
delta_tx_errors=$(( tx_errors_actuel - tx_errors_precedent ))

# Gestion du dépassement de compteur (valeur négative)
if [[ "${delta_rx_bytes}" -lt 0 ]]; then delta_rx_bytes=0; fi
if [[ "${delta_tx_bytes}" -lt 0 ]]; then delta_tx_bytes=0; fi
if [[ "${delta_rx_errors}" -lt 0 ]]; then delta_rx_errors=0; fi
if [[ "${delta_tx_errors}" -lt 0 ]]; then delta_tx_errors=0; fi

# --- Calcul des débits en Mbit/s (octets -> bits -> Mbit) ---
# Formule : (delta_octets * 8) / (delta_temps * 1_000_000)
# Utilisation de l'arithmétique entière en millièmes de Mbit/s pour la précision
rx_mbps_millieme=$(( (delta_rx_bytes * 8 * 1000) / (delta_temps * 1000000) ))
tx_mbps_millieme=$(( (delta_tx_bytes * 8 * 1000) / (delta_temps * 1000000) ))

rx_mbps_entier=$(( rx_mbps_millieme / 1000 ))
rx_mbps_decimal=$(( rx_mbps_millieme % 1000 ))
tx_mbps_entier=$(( tx_mbps_millieme / 1000 ))
tx_mbps_decimal=$(( tx_mbps_millieme % 1000 ))

rx_mbps="${rx_mbps_entier}.${rx_mbps_decimal}"
tx_mbps="${tx_mbps_entier}.${tx_mbps_decimal}"

# --- Calcul des erreurs/s ---
rx_err_s=$(( delta_rx_errors / delta_temps ))
tx_err_s=$(( delta_tx_errors / delta_temps ))

# --- Construction des perfdata ---
perfdata="rx_mbps=${rx_mbps};${WARN};${CRIT} tx_mbps=${tx_mbps};${WARN};${CRIT} rx_errors=${rx_err_s} tx_errors=${tx_err_s}"

# --- Évaluation des seuils (comparaison entière) ---
debit_max=${rx_mbps_entier}
if [[ "${tx_mbps_entier}" -gt "${debit_max}" ]]; then
    debit_max=${tx_mbps_entier}
fi

if [[ "${debit_max}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Interface ${interface} : RX=${rx_mbps} Mbit/s TX=${tx_mbps} Mbit/s | ${perfdata}"
    exit ${CRITICAL}
elif [[ "${debit_max}" -ge "${WARN}" ]]; then
    echo "WARNING - Interface ${interface} : RX=${rx_mbps} Mbit/s TX=${tx_mbps} Mbit/s | ${perfdata}"
    exit ${WARNING}
else
    echo "OK - Interface ${interface} : RX=${rx_mbps} Mbit/s TX=${tx_mbps} Mbit/s | ${perfdata}"
    exit ${OK}
fi
