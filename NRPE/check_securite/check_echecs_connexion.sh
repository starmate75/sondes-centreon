#!/usr/bin/env bash
# =============================================================================
# NOM         : check_echecs_connexion.sh
# DESCRIPTION : Compte les échecs d'authentification SSH sur les X dernières minutes
# USAGE       : check_echecs_connexion.sh [-w <warn>] [-c <crit>] [-t <timeout>] [-m <minutes>] [-l <logfile>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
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
LOGFILE=""

# Affichage de l'aide
usage() {
    echo "Usage: $(basename "$0") [-w <warn>] [-c <crit>] [-t <timeout>] [-m <minutes>] [-l <logfile>]"
    echo "  -w  Seuil warning (défaut: ${WARN})"
    echo "  -c  Seuil critical (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -m  Fenêtre d'analyse en minutes (défaut: ${MINUTES})"
    echo "  -l  Fichier de log à analyser (défaut: journal systemd, sinon /var/log/auth.log ou /var/log/secure)"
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

if ! [[ "${MINUTES}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - La fenêtre (-m) doit être un nombre entier de minutes"
    exit "${UNKNOWN}"
fi

if [[ "${WARN}" -ge "${CRIT}" ]]; then
    echo "UNKNOWN - Le seuil warning doit être inférieur au seuil critical"
    exit "${UNKNOWN}"
fi

readonly MOTIF="Failed password|authentication failure|Invalid user|Failed publickey"

# Lignes du fichier $1 datées de moins de MINUTES, horodatage ISO (rsyslog
# récent) ou « Dec 22 10:00:00 » (traditionnel, sans année)
lignes_recentes() {
    timeout "${TIMEOUT}" cat "$1" 2>/dev/null | awk -v limite="$(date -d "${MINUTES} minutes ago" +%s)" \
        -v limite_iso="$(date -d "${MINUTES} minutes ago" +%Y-%m-%dT%H:%M:%S)" -v annee="$(date +%Y)" -v maintenant="$(date +%s)" '
        /^[0-9][0-9][0-9][0-9]-/ { if (substr($1, 1, 19) >= limite_iso) print; next }
        {
            mois = (index("JanFebMarAprMayJunJulAugSepOctNovDec", $1) + 2) / 3
            split($3, h, ":")
            t = mktime(annee " " mois " " $2 " " h[1] " " h[2] " " h[3])
            if (t > maintenant + 86400) t = mktime((annee - 1) " " mois " " $2 " " h[1] " " h[2] " " h[3])
            if (t >= limite) print
        }'
}

# Un journal ou un fichier illisible ne rend rien, comme une heure sans échec :
# la source n'est retenue qu'une fois sa lecture établie
if [[ -z "${LOGFILE}" && -n "$(timeout "${TIMEOUT}" journalctl -q -n 1 --no-pager _PID=1 2>/dev/null)" ]]; then
    # Par identifiant et non par unité : « ssh » sur Debian, « sshd » sur EL, et
    # sshd-session depuis OpenSSH 9.8
    lignes=$(timeout "${TIMEOUT}" journalctl -q --no-pager --since "${MINUTES} minutes ago" \
        SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sshd-session SYSLOG_IDENTIFIER=sshd-auth 2>/dev/null)
    if [[ $? -eq 124 ]]; then
        echo "UNKNOWN - Lecture du journal interrompue après ${TIMEOUT}s"
        exit "${UNKNOWN}"
    fi
else
    if [[ -z "${LOGFILE}" ]]; then
        LOGFILE="/var/log/auth.log"
        [[ -f /var/log/secure ]] && LOGFILE="/var/log/secure"
    fi
    if [[ ! -r "${LOGFILE}" ]]; then
        echo "UNKNOWN - Aucune source lisible par $(id -un) : journal systemd (groupe systemd-journal) ni ${LOGFILE} (groupe adm)"
        exit "${UNKNOWN}"
    fi
    lignes=$(lignes_recentes "${LOGFILE}")
fi
nb_echecs=$(grep -ciE "${MOTIF}" <<< "${lignes}")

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
