#!/usr/bin/env bash
# =============================================================================
# NOM         : check_apache.sh
# DESCRIPTION : Vérifie l'état d'Apache via mod_status (/server-status?auto)
# USAGE       : check_apache.sh [-H <host>] [-p <port>] [-u <url_path>] [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification locale d'Apache :
#   ./check_apache.sh
#
#   Serveur distant avec seuils personnalisés :
#   ./check_apache.sh -H 10.172.120.185 -p 80 -w 70 -c 90
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_apache.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_apache]=/usr/lib/nagios/plugins/check_apache.sh -H $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_apache -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_apache : /usr/lib/nagios/plugins/check_apache.sh -H $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_apache!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
HOTE="localhost"
PORT="80"
URL_PATH="/server-status"
SEUIL_WARNING=80
SEUIL_CRITICAL=95
TIMEOUT=10

# --- Aide ---
usage() {
    echo "Usage: $(basename "$0") [-H <host>] [-p <port>] [-u <url_path>] [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo "  -H  Hôte cible              (défaut: localhost)"
    echo "  -p  Port HTTP               (défaut: 80)"
    echo "  -u  Chemin URL mod_status   (défaut: /server-status)"
    echo "  -w  Seuil warning en %      (défaut: 80)"
    echo "  -c  Seuil critical en %     (défaut: 95)"
    echo "  -t  Timeout en secondes     (défaut: 10)"
    exit $UNKNOWN
}

# --- Lecture des options ---
while getopts "H:p:u:w:c:t:h" opt; do
    case "$opt" in
        H) HOTE="$OPTARG" ;;
        p) PORT="$OPTARG" ;;
        u) URL_PATH="$OPTARG" ;;
        w) SEUIL_WARNING="$OPTARG" ;;
        c) SEUIL_CRITICAL="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Vérification cohérence seuils ---
if [[ "$SEUIL_WARNING" -ge "$SEUIL_CRITICAL" ]]; then
    echo "UNKNOWN - Le seuil warning ($SEUIL_WARNING) doit être inférieur au seuil critical ($SEUIL_CRITICAL)"
    exit $UNKNOWN
fi

# --- Appel mod_status ---
url="http://${HOTE}:${PORT}${URL_PATH}?auto"
sortie=$(timeout "${TIMEOUT}" curl -s -o /dev/null -w "%{http_code}" "${url}" 2>/dev/null)
code_http="$sortie"

if [[ "$code_http" != "200" ]]; then
    echo "CRITICAL - mod_status inaccessible (HTTP ${code_http}) sur ${url}"
    exit $CRITICAL
fi

# --- Récupération du contenu ---
contenu=$(timeout "${TIMEOUT}" curl -s "${url}" 2>/dev/null)

if [[ -z "$contenu" ]]; then
    echo "CRITICAL - Réponse vide de mod_status sur ${url}"
    exit $CRITICAL
fi

# --- Extraction des métriques ---
busy_workers=$(awk  'tolower($0) ~ /^busyworkers:/  {print $2; exit}' <<< "$contenu")
idle_workers=$(awk  'tolower($0) ~ /^idleworkers:/  {print $2; exit}' <<< "$contenu")
req_per_sec=$(awk   'tolower($0) ~ /^reqpersec:/    {print $2; exit}' <<< "$contenu")
bytes_per_sec=$(awk 'tolower($0) ~ /^bytespersec:/  {print $2; exit}' <<< "$contenu")

# --- Validation des valeurs extraites ---
if [[ -z "$busy_workers" || -z "$idle_workers" ]]; then
    echo "UNKNOWN - Impossible de parser mod_status (BusyWorkers/IdleWorkers manquants). mod_status activé ?"
    exit $UNKNOWN
fi

# Valeurs par défaut si absentes
req_per_sec="${req_per_sec:-0}"
bytes_per_sec="${bytes_per_sec:-0}"

# --- Calcul du ratio workers busy ---
total_workers=$(( busy_workers + idle_workers ))

if [[ "$total_workers" -eq 0 ]]; then
    echo "UNKNOWN - Total workers = 0, impossible de calculer le ratio"
    exit $UNKNOWN
fi

# Calcul en entier (pourcentage arrondi)
ratio_busy=$(( busy_workers * 100 / total_workers ))

# --- Évaluation des seuils ---
if [[ "$ratio_busy" -ge "$SEUIL_CRITICAL" ]]; then
    echo "CRITICAL - Workers occupés : ${ratio_busy}% (${busy_workers}/${total_workers}) | 'busy_workers'=${busy_workers};${SEUIL_WARNING};${SEUIL_CRITICAL} 'idle_workers'=${idle_workers} 'req_per_sec'=${req_per_sec}"
    exit $CRITICAL
elif [[ "$ratio_busy" -ge "$SEUIL_WARNING" ]]; then
    echo "WARNING - Workers occupés : ${ratio_busy}% (${busy_workers}/${total_workers}) | 'busy_workers'=${busy_workers};${SEUIL_WARNING};${SEUIL_CRITICAL} 'idle_workers'=${idle_workers} 'req_per_sec'=${req_per_sec}"
    exit $WARNING
else
    echo "OK - Workers occupés : ${ratio_busy}% (${busy_workers}/${total_workers}), ${req_per_sec} req/s | 'busy_workers'=${busy_workers};${SEUIL_WARNING};${SEUIL_CRITICAL} 'idle_workers'=${idle_workers} 'req_per_sec'=${req_per_sec}"
    exit $OK
fi
