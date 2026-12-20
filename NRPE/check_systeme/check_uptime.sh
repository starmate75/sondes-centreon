#!/usr/bin/env bash
# =============================================================================
# NOM         : check_uptime.sh
# DESCRIPTION : Vérifie l'uptime du système — détecte les redémarrages récents
# USAGE       : check_uptime.sh [-w <warn_minutes>] [-c <crit_minutes>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES    :
#   check_uptime.sh -w 10 -c 5
#   check_uptime.sh -w 60 -c 30 -t 5
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Alerte si uptime < 10 minutes (redémarrage récent) :
#   ./check_uptime.sh
#
#   Seuils personnalisés :
#   ./check_uptime.sh -w 30 -c 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_uptime.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_uptime]=/usr/lib/nagios/plugins/check_uptime.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_uptime -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_uptime : /usr/lib/nagios/plugins/check_uptime.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_uptime!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
seuil_warning=10
seuil_critical=5

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-w <warn_minutes>] [-c <crit_minutes>] [-t <timeout>]"
    echo "  -w  Seuil WARNING en minutes (défaut: 10)"
    echo "  -c  Seuil CRITICAL en minutes (défaut: 5)"
    echo "  -t  Timeout en secondes (défaut: 10)"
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

if [[ "${seuil_critical}" -ge "${seuil_warning}" ]]; then
    echo "UNKNOWN - Le seuil CRITICAL (${seuil_critical}) doit être inférieur au seuil WARNING (${seuil_warning})"
    exit "${UNKNOWN}"
fi

# --- Lecture de /proc/uptime ---
if [[ ! -r /proc/uptime ]]; then
    echo "UNKNOWN - Impossible de lire /proc/uptime"
    exit "${UNKNOWN}"
fi

# /proc/uptime contient : <secondes_uptime> <secondes_idle>
uptime_secondes=$(awk '{print int($1)}' /proc/uptime)

if [[ -z "${uptime_secondes}" ]]; then
    echo "UNKNOWN - Impossible de récupérer l'uptime depuis /proc/uptime"
    exit "${UNKNOWN}"
fi

# Conversion en minutes (entier)
uptime_minutes=$(( uptime_secondes / 60 ))

# Calcul pour l'affichage lisible
uptime_jours=$(( uptime_minutes / 1440 ))
uptime_heures=$(( (uptime_minutes % 1440) / 60 ))
uptime_mins=$(( uptime_minutes % 60 ))

# Construction du message lisible
if [[ "${uptime_jours}" -gt 0 ]]; then
    msg_uptime="${uptime_jours}j ${uptime_heures}h ${uptime_mins}min"
else
    msg_uptime="${uptime_heures}h ${uptime_mins}min"
fi

# --- Perfdata ---
perfdata="'uptime_minutes'=${uptime_minutes};${seuil_warning};${seuil_critical};0;"

# --- Évaluation des seuils ---
if [[ "${uptime_minutes}" -lt "${seuil_critical}" ]]; then
    echo "CRITICAL - Redémarrage récent détecté ! Uptime : ${msg_uptime} (${uptime_minutes} min < seuil critique ${seuil_critical} min) | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${uptime_minutes}" -lt "${seuil_warning}" ]]; then
    echo "WARNING - Uptime faible : ${msg_uptime} (${uptime_minutes} min < seuil warning ${seuil_warning} min) | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Uptime : ${msg_uptime} (${uptime_minutes} min) | ${perfdata}"
    exit "${OK}"
fi
