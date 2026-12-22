#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_url_http_https_autosigne.sh
# Description : Vérifie la disponibilité d'une URL avec certificat auto-signé
# Date        : 2026-12-22
# Version     : 2.1
# Usage       : ./check_url_http_https_autosigne.sh -u <url> [-t <timeout>] [-w <warn>] [-c <crit>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification d'une URL avec certificat auto-signé :
#   ./check_url_http_https_autosigne.sh -u https://10.172.120.44/centreon
#
#   Avec seuils de temps de réponse :
#   ./check_url_http_https_autosigne.sh -u https://mon-srv.local -w 2 -c 5 -t 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_url_http_https_autosigne.sh -u $_SERVICEURL$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_url_http_https_autosigne]=/usr/lib/nagios/plugins/check_url_http_https_autosigne.sh -u $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_url_http_https_autosigne -a $_SERVICEURL$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_url_http_https_autosigne : /usr/lib/nagios/plugins/check_url_http_https_autosigne.sh -u $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_url_http_https_autosigne!$_SERVICEURL$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# ── Fonctions ──────────────────────────────────────────────────────────────


# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
afficher_aide() {
    echo "Usage : $(basename "$0") -u <url> [-t <timeout>] [-w <warn>] [-c <crit>]"
    echo ""
    echo "  -u  URL à vérifier, avec http:// ou https:// (obligatoire)"
    echo "  -t  Timeout en secondes (défaut: 10)"
    echo "  -w  Seuil WARNING en secondes pour le temps de réponse (défaut: 2)"
    echo "  -c  Seuil CRITICAL en secondes pour le temps de réponse (défaut: 5)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Note : la vérification du certificat SSL est désactivée (-k) pour les certificats auto-signés."
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
url=""
timeout=10
warn_time=2
crit_time=5

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "u:t:w:c:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        t) timeout="$OPTARG" ;;
        w) warn_time="$OPTARG" ;;
        c) crit_time="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${url:-}" ]] && { echo "UNKNOWN - URL manquante (-u)"; exit $UNKNOWN; }

# ── Vérification que curl est disponible ──────────────────────────────────
if ! command -v curl > /dev/null 2>&1; then
    echo "UNKNOWN - curl n'est pas installé"
    exit $UNKNOWN
fi

# ── Appel curl avec -k pour ignorer la vérification du certificat auto-signé
CURL_OUTPUT=$(curl -o /dev/null -s -w "%{http_code} %{time_total}" --max-time "$timeout" -k "$url")
CURL_EXIT=$?

HTTP_CODE=$(echo "$CURL_OUTPUT" | awk '{print $1}')
RESPONSE_TIME=$(echo "$CURL_OUTPUT" | awk '{print $2}')

if [[ "$CURL_EXIT" -eq 28 ]]; then
    echo "CRITICAL - Timeout après ${timeout}s pour $url"
    exit $CRITICAL
elif [[ "$CURL_EXIT" -ne 0 ]]; then
    echo "CRITICAL - Erreur réseau (code curl: $CURL_EXIT) pour $url"
    exit $CRITICAL
fi

PERFDATA="response_time=${RESPONSE_TIME}s;${warn_time};${crit_time};0"

if [[ "$HTTP_CODE" -ge 500 ]]; then
    echo "CRITICAL - HTTP $HTTP_CODE pour $url | $PERFDATA"
    exit $CRITICAL
elif [[ "$HTTP_CODE" -ge 400 ]]; then
    echo "WARNING - HTTP $HTTP_CODE pour $url | $PERFDATA"
    exit $WARNING
elif [[ "$HTTP_CODE" -ge 200 && "$HTTP_CODE" -lt 400 ]]; then
    if LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$crit_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
        echo "CRITICAL - HTTP $HTTP_CODE mais temps de réponse trop long: ${RESPONSE_TIME}s pour $url | $PERFDATA"
        exit $CRITICAL
    elif LC_ALL=C awk -v a="$RESPONSE_TIME" -v b="$warn_time" 'BEGIN { exit !(a + 0 > b + 0) }'; then
        echo "WARNING - HTTP $HTTP_CODE mais temps de réponse lent: ${RESPONSE_TIME}s pour $url | $PERFDATA"
        exit $WARNING
    else
        echo "OK - HTTP $HTTP_CODE, temps de réponse: ${RESPONSE_TIME}s pour $url | $PERFDATA"
        exit $OK
    fi
else
    echo "UNKNOWN - Code HTTP inattendu: $HTTP_CODE pour $url"
    exit $UNKNOWN
fi
