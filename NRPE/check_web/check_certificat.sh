#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_certificat.sh
# Description : Vérifie la validité et la date d'expiration d'un certificat SSL,
#               présenté par un service réseau (-H/-p) ou lu dans un fichier
#               PEM local (-f, ex. certificat-autorité des agents Centreon).
# Date        : 2026-12-22
# Version     : 2.3
# Usage       : ./check_certificat.sh -H <host> [-p <port>] | -f <fichier.pem> [-w <warn_days>] [-c <crit_days>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification du certificat sur le port 443 :
#   ./check_certificat.sh -H monserveur.exemple.com
#
#   Port SMTP avec TLS :
#   ./check_certificat.sh -H mail.exemple.com -p 587 -w 60 -c 14
#
#   Certificat lu dans un fichier :
#   ./check_certificat.sh -f /etc/pki/centreon-agent.crt -w 60 -c 30
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_certificat.sh -H $HOSTADDRESS$ -p $_SERVICEPORT$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_certificat]=/usr/lib/nagios/plugins/check_certificat.sh -H $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_certificat -a $HOSTADDRESS$ $_SERVICEPORT$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_certificat : /usr/lib/nagios/plugins/check_certificat.sh -H $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_certificat!$HOSTADDRESS$!$_SERVICEPORT$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
    echo "Usage : $(basename "$0") -H <host> [-p <port>] | -f <fichier.pem> [-w <warn_days>] [-c <crit_days>]"
    echo ""
    echo "  -H  Hôte à vérifier, sans https:// (obligatoire sans -f)"
    echo "  -f  Fichier PEM local à vérifier au lieu d'un hôte"
    echo "  -p  Port HTTPS (défaut: 443)"
    echo "  -w  Seuil WARNING en jours avant expiration (défaut: 30)"
    echo "  -c  Seuil CRITICAL en jours avant expiration (défaut: 14)"
    echo "  -h  Afficher cette aide"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
host=""
fichier=""
port=443
warn_days=30
crit_days=14

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:p:f:w:c:h" opt; do
    case $opt in
        H) host="$OPTARG" ;;
        p) port="$OPTARG" ;;
        f) fichier="$OPTARG" ;;
        w) warn_days="$OPTARG" ;;
        c) crit_days="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
[[ -z "${host:-}" && -z "${fichier:-}" ]] && { echo "UNKNOWN - Hôte (-H) ou fichier (-f) manquant"; exit $UNKNOWN; }

# ── Vérification que openssl est disponible ────────────────────────────────
if ! command -v openssl > /dev/null 2>&1; then
    echo "UNKNOWN - openssl n'est pas installé"
    exit $UNKNOWN
fi

# ── Récupération de la date d'expiration du certificat ────────────────────
if [[ -n "$fichier" ]]; then
    if [[ ! -r "$fichier" ]]; then
        echo "UNKNOWN - Fichier certificat illisible : $fichier"
        exit $UNKNOWN
    fi
    EXPIRY_DATE=$(openssl x509 -in "$fichier" -noout -enddate 2>/dev/null | cut -d= -f2)
    host="$fichier"
    if [[ -z "$EXPIRY_DATE" ]]; then
        echo "UNKNOWN - Fichier $fichier : certificat PEM illisible"
        exit $UNKNOWN
    fi
else
    # Une IP n'est pas un SNI valide (RFC 6066) : le serveur OTel de centengine le journalise en erreur
    sni=(-servername "$host")
    [[ "$host" =~ ^[0-9.]+$ || "$host" == *:* ]] && sni=()
    EXPIRY_DATE=$(echo | timeout 20 openssl s_client "${sni[@]}" -connect "$host:$port" 2>/dev/null \
        | openssl x509 -noout -enddate 2>/dev/null \
        | cut -d= -f2)
    if [[ -z "$EXPIRY_DATE" ]]; then
        echo "CRITICAL - Impossible de récupérer le certificat SSL de $host:$port"
        exit $CRITICAL
    fi
fi

# ── Conversion en timestamp ────────────────────────────────────────────────
EXPIRY_TIMESTAMP=$(date -d "$EXPIRY_DATE" +%s 2>/dev/null) || {
    echo "UNKNOWN - Impossible de parser la date d'expiration du certificat: $EXPIRY_DATE"
    exit $UNKNOWN
}

NOW_TIMESTAMP=$(date +%s)
DAYS_LEFT=$(( (EXPIRY_TIMESTAMP - NOW_TIMESTAMP) / 86400 ))

PERFDATA="days_left=${DAYS_LEFT};${warn_days};${crit_days};0"

if [[ "$DAYS_LEFT" -le 0 ]]; then
    echo "CRITICAL - Certificat SSL expiré depuis $((DAYS_LEFT * -1)) jour(s) pour $host | $PERFDATA"
    exit $CRITICAL
elif [[ "$DAYS_LEFT" -le "$crit_days" ]]; then
    echo "CRITICAL - Certificat SSL expire dans $DAYS_LEFT jour(s) pour $host | $PERFDATA"
    exit $CRITICAL
elif [[ "$DAYS_LEFT" -le "$warn_days" ]]; then
    echo "WARNING - Certificat SSL expire dans $DAYS_LEFT jour(s) pour $host | $PERFDATA"
    exit $WARNING
else
    echo "OK - Certificat SSL valide encore $DAYS_LEFT jour(s) pour $host | $PERFDATA"
    exit $OK
fi
