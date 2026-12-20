#!/usr/bin/env bash
# =============================================================================
# NOM         : check_phpfpm.sh
# DESCRIPTION : Vérifie l'état de PHP-FPM via la page de statut HTTP
# USAGE       : check_phpfpm.sh [-H <host>] [-p <port>] [-u <url>] [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification locale de PHP-FPM :
#   ./check_phpfpm.sh
#
#   Avec hôte et seuils personnalisés :
#   ./check_phpfpm.sh -H 10.172.120.185 -p 80 -w 70 -c 90
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_phpfpm.sh -H $HOSTADDRESS$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_phpfpm]=/usr/lib/nagios/plugins/check_phpfpm.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_phpfpm -a $HOSTADDRESS$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_phpfpm : /usr/lib/nagios/plugins/check_phpfpm.sh -H $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_phpfpm!$HOSTADDRESS$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Répertoire cache ---
readonly CACHE_DIR="/var/cache/centreon"
readonly CACHE_FILE="${CACHE_DIR}/phpfpm_maxchildren.cache"

# --- Valeurs par défaut ---
HOTE="localhost"
PORT="80"
URL_PATH="/fpm-status"
SEUIL_WARNING=80
SEUIL_CRITICAL=95
TIMEOUT=10

# --- Aide ---
usage() {
    echo "Usage: $(basename "$0") [-H <host>] [-p <port>] [-u <url>] [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo "  -H  Hôte cible              (défaut: localhost)"
    echo "  -p  Port HTTP               (défaut: 80)"
    echo "  -u  Chemin URL statut FPM   (défaut: /fpm-status)"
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

# --- Appel statut PHP-FPM ---
url="http://${HOTE}:${PORT}${URL_PATH}"
code_http=$(timeout "${TIMEOUT}" curl -s -o /dev/null -w "%{http_code}" "${url}" 2>/dev/null)

if [[ "$code_http" != "200" ]]; then
    echo "CRITICAL - Page de statut PHP-FPM inaccessible (HTTP ${code_http}) sur ${url}"
    exit $CRITICAL
fi

# --- Récupération du contenu ---
contenu=$(timeout "${TIMEOUT}" curl -s "${url}" 2>/dev/null)

if [[ -z "$contenu" ]]; then
    echo "CRITICAL - Réponse vide de la page de statut PHP-FPM sur ${url}"
    exit $CRITICAL
fi

# --- Extraction des métriques ---
active_processes=$(awk     'tolower($0) ~ /active processes/     {print $NF}' <<< "$contenu")
idle_processes=$(awk       'tolower($0) ~ /idle processes/       {print $NF}' <<< "$contenu")
total_processes=$(awk      'tolower($0) ~ /total processes/      {print $NF}' <<< "$contenu")
max_children_reached=$(awk 'tolower($0) ~ /max children reached/ {print $NF}' <<< "$contenu")

# --- Validation des valeurs extraites ---
if [[ -z "$active_processes" || -z "$total_processes" ]]; then
    echo "UNKNOWN - Impossible de parser la page de statut PHP-FPM. La page /fpm-status est-elle configurée ?"
    exit $UNKNOWN
fi

# Valeurs par défaut si absentes
idle_processes="${idle_processes:-0}"
max_children_reached="${max_children_reached:-0}"

# --- Vérification du cache pour max_children_reached ---
# Créer le répertoire cache si nécessaire
if [[ ! -d "$CACHE_DIR" ]]; then
    mkdir -p "$CACHE_DIR" 2>/dev/null || true
fi

alerte_max_children=0
msg_max_children=""

if [[ -f "$CACHE_FILE" ]]; then
    # Lire la valeur précédente
    precedent_max=$(cat "$CACHE_FILE" 2>/dev/null || echo "0")
    if [[ "$max_children_reached" -gt "$precedent_max" ]]; then
        alerte_max_children=1
        msg_max_children=" | ALERTE: max_children_reached a augmenté (${precedent_max} -> ${max_children_reached})"
    fi
    # Mettre à jour le cache
    echo "$max_children_reached" > "$CACHE_FILE" 2>/dev/null || true
else
    # Première exécution : créer le fichier cache
    echo "$max_children_reached" > "$CACHE_FILE" 2>/dev/null || true
    echo "OK - Première exécution, cache initialisé. Processus actifs: ${active_processes}/${total_processes} | 'active'=${active_processes};${SEUIL_WARNING};${SEUIL_CRITICAL} 'idle'=${idle_processes} 'max_children_reached'=${max_children_reached}"
    exit $OK
fi

# --- Calcul du ratio processus actifs ---
if [[ "$total_processes" -eq 0 ]]; then
    echo "UNKNOWN - Total processus PHP-FPM = 0"
    exit $UNKNOWN
fi

ratio_actif=$(( active_processes * 100 / total_processes ))

# --- Perfdata ---
perfdata="'active'=${active_processes};${SEUIL_WARNING};${SEUIL_CRITICAL} 'idle'=${idle_processes} 'max_children_reached'=${max_children_reached}"

# --- Évaluation des seuils ---
if [[ "$alerte_max_children" -eq 1 ]]; then
    echo "CRITICAL - max_children_reached en hausse (${precedent_max} -> ${max_children_reached}), processus actifs: ${ratio_actif}% | ${perfdata}"
    exit $CRITICAL
elif [[ "$ratio_actif" -ge "$SEUIL_CRITICAL" ]]; then
    echo "CRITICAL - Processus PHP-FPM actifs: ${ratio_actif}% (${active_processes}/${total_processes})${msg_max_children} | ${perfdata}"
    exit $CRITICAL
elif [[ "$ratio_actif" -ge "$SEUIL_WARNING" ]]; then
    echo "WARNING - Processus PHP-FPM actifs: ${ratio_actif}% (${active_processes}/${total_processes}) | ${perfdata}"
    exit $WARNING
else
    echo "OK - Processus PHP-FPM actifs: ${ratio_actif}% (${active_processes}/${total_processes}) | ${perfdata}"
    exit $OK
fi
