#!/usr/bin/env bash
# =============================================================================
# NOM         : check_echecs_connexion.sh
# DESCRIPTION : Compte les échecs d'authentification SSH sur les X dernières minutes
# USAGE       : check_echecs_connexion.sh [-w <warn>] [-c <crit>] [-t <timeout>] [-m <minutes>] [-l <logfile>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification sur les 60 dernières minutes :
#   ./check_echecs_connexion.sh
#
#   Avec fenêtre temporelle et seuils personnalisés :
#   ./check_echecs_connexion.sh -w 5 -c 20 -m 30
#
#   Avec fichier de log alternatif (ex: Rocky Linux) :
#   ./check_echecs_connexion.sh -l /var/log/secure -w 10 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_echecs_connexion.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$ -m $_SERVICEWINDOW$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_echecs_connexion]=/usr/lib/nagios/plugins/check_echecs_connexion.sh -w $ARG1$ -c $ARG2$ -m $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_echecs_connexion -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$ $_SERVICEWINDOW$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_echecs_connexion : /usr/lib/nagios/plugins/check_echecs_connexion.sh -w $ARG1$ -c $ARG2$ -m $ARG3$
#   Commande Centreon :
#   check_echecs_connexion!$_SERVICEWARNING$$!$_SERVICECRITICAL$$!$_SERVICEWINDOW$$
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
WARN=10
CRIT=50
MINUTES=60
LOGFILE="/var/log/auth.log"

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-w <warn>] [-c <crit>] [-t <timeout>] [-m <minutes>] [-l <logfile>]"
    echo "  -w  Seuil warning (défaut: ${WARN})"
    echo "  -c  Seuil critical (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -m  Fenêtre d'analyse en minutes (défaut: ${MINUTES})"
    echo "  -l  Fichier de log à analyser (défaut: ${LOGFILE})"
    exit "${UNKNOWN}"
}

# Lecture des options
while getopts "w:c:t:m:l:h" opt; do
    case "${opt}" in
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        m) MINUTES="${OPTARG}" ;;
        l) LOGFILE="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit "${UNKNOWN}" ;;
    esac
done

# Vérification que les seuils sont numériques
if ! [[ "${WARN}" =~ ^[0-9]+$ ]] || ! [[ "${CRIT}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Les seuils doivent être des entiers positifs"
    exit "${UNKNOWN}"
fi

if [[ "${WARN}" -ge "${CRIT}" ]]; then
    echo "UNKNOWN - Le seuil warning doit être inférieur au seuil critical"
    exit "${UNKNOWN}"
fi

# Comptage des échecs d'authentification
compter_echecs() {
    local nb_echecs=0
    local date_limite

    # Calcul de la date limite (maintenant - MINUTES)
    date_limite=$(date -d "${MINUTES} minutes ago" "+%b %_d %H:%M" 2>/dev/null)
    if [[ $? -ne 0 ]]; then
        # Fallback si la date -d n'est pas disponible
        date_limite=$(date "+%b %_d %H:%M")
    fi

    # Tentative via journalctl si systemd disponible
    if command -v journalctl &>/dev/null; then
        nb_echecs=$(timeout "${TIMEOUT}" journalctl -u sshd --since "${MINUTES} minutes ago" --no-pager 2>/dev/null \
            | grep -ciE "Failed password|authentication failure|Invalid user|Failed publickey" || true)
    fi

    # Si journalctl n'a rien retourné, on essaie le fichier de log
    if [[ "${nb_echecs}" -eq 0 ]] && [[ -f "${LOGFILE}" ]]; then
        nb_echecs=$(timeout "${TIMEOUT}" grep -ciE "Failed password|authentication failure|Invalid user|Failed publickey" "${LOGFILE}" 2>/dev/null || true)
    fi

    echo "${nb_echecs}"
}

# Vérification de la disponibilité des sources de log
if ! command -v journalctl &>/dev/null && [[ ! -f "${LOGFILE}" ]]; then
    echo "UNKNOWN - Aucune source de log disponible (journalctl absent et ${LOGFILE} introuvable)"
    exit "${UNKNOWN}"
fi

# Exécution du comptage
nb_echecs=$(compter_echecs)

# Vérification du résultat
if ! [[ "${nb_echecs}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Impossible de compter les échecs d'authentification"
    exit "${UNKNOWN}"
fi

# Évaluation des seuils
perfdata="'echecs_auth'=${nb_echecs};${WARN};${CRIT}"

if [[ "${nb_echecs}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${nb_echecs} échecs d'authentification détectés sur les ${MINUTES} dernières minutes | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${nb_echecs}" -ge "${WARN}" ]]; then
    echo "WARNING - ${nb_echecs} échecs d'authentification détectés sur les ${MINUTES} dernières minutes | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - ${nb_echecs} échecs d'authentification sur les ${MINUTES} dernières minutes | ${perfdata}"
    exit "${OK}"
fi
