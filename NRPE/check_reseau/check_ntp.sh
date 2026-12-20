#!/usr/bin/env bash
# =============================================================================
# NOM         : check_ntp.sh
# DESCRIPTION : Vérifie la synchronisation NTP et le décalage horloge (offset)
# USAGE       : check_ntp.sh [-w <warn_ms>] [-c <crit_ms>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-10-14
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES    :
#   check_ntp.sh
#   check_ntp.sh -w 100 -c 500
#   check_ntp.sh -w 50 -c 200 -t 10
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=100ms, crit=500ms) :
#   ./check_ntp.sh
#
#   Avec seuils plus stricts :
#   ./check_ntp.sh -w 50 -c 200 -t 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_ntp.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_ntp]=/usr/lib/nagios/plugins/check_ntp.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_ntp -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_ntp : /usr/lib/nagios/plugins/check_ntp.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_ntp!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=15
seuil_warning=100
seuil_critical=500

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-w <warn_ms>] [-c <crit_ms>] [-t <timeout>]"
    echo "  -w  Seuil WARNING sur l'offset en ms (défaut: 100)"
    echo "  -c  Seuil CRITICAL sur l'offset en ms (défaut: 500)"
    echo "  -t  Timeout en secondes (défaut: 15)"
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

if [[ "${seuil_warning}" -ge "${seuil_critical}" ]]; then
    echo "UNKNOWN - Le seuil WARNING (${seuil_warning}ms) doit être inférieur au seuil CRITICAL (${seuil_critical}ms)"
    exit "${UNKNOWN}"
fi

# --- Variables résultat ---
offset_ms=""
stratum=""
synchronise=0
methode=""

# --- Méthode 1 : chronyc tracking (chrony) ---
if command -v chronyc &>/dev/null; then
    methode="chrony"
    sortie_chrony=$(timeout "${TIMEOUT}" chronyc tracking 2>/dev/null)
    code_chrony=$?

    if [[ "${code_chrony}" -eq 124 ]]; then
        echo "UNKNOWN - Timeout dépassé lors de l'exécution de 'chronyc tracking'"
        exit "${UNKNOWN}"
    fi

    if [[ "${code_chrony}" -eq 0 ]] && [[ -n "${sortie_chrony}" ]]; then
        # Vérification de la synchronisation
        if echo "${sortie_chrony}" | grep -qi 'Reference ID.*0\.0\.0\.0\|not synchronised\|Leap status.*Not synchronised'; then
            synchronise=0
        else
            synchronise=1
        fi

        # Extraction du Stratum
        stratum=$(echo "${sortie_chrony}" | awk 'tolower($0) ~ /stratum/ {print $3; exit}')

        # Extraction de l'offset en secondes (Last offset ou System time)
        offset_brut=$(echo "${sortie_chrony}" | grep -i 'Last offset\|System time' | head -1 | awk '{print $4}' | sed 's/[^0-9.-]//g')

        if [[ -n "${offset_brut}" ]]; then
            # Conversion secondes -> millisecondes (suppression du signe négatif pour la valeur absolue)
            offset_abs=$(echo "${offset_brut}" | sed 's/-//')
            # Multiplication par 1000 avec bc (gestion des décimales)
            if command -v bc &>/dev/null; then
                offset_ms=$(echo "scale=0; ${offset_abs} * 1000 / 1" | bc 2>/dev/null)
            else
                # Fallback : conversion approximative sans bc
                offset_ms=$(awk "BEGIN {printf \"%d\", ${offset_abs} * 1000}")
            fi
        fi
    fi
fi

# --- Méthode 2 : ntpq -p (ntpd) ---
if [[ -z "${offset_ms}" ]] && command -v ntpq &>/dev/null; then
    methode="ntpd"
    sortie_ntpq=$(timeout "${TIMEOUT}" ntpq -p 2>/dev/null)
    code_ntpq=$?

    if [[ "${code_ntpq}" -eq 124 ]]; then
        echo "UNKNOWN - Timeout dépassé lors de l'exécution de 'ntpq -p'"
        exit "${UNKNOWN}"
    fi

    if [[ "${code_ntpq}" -eq 0 ]] && [[ -n "${sortie_ntpq}" ]]; then
        # Chercher le serveur actif (ligne commençant par *)
        serveur_actif=$(echo "${sortie_ntpq}" | grep '^\*' | head -1)

        if [[ -n "${serveur_actif}" ]]; then
            synchronise=1
            # L'offset est la 9ème colonne en ms (float)
            offset_ntpq=$(echo "${serveur_actif}" | awk '{print $9}' | sed 's/-//')
            stratum=$(echo "${serveur_actif}" | awk '{print $3}')

            if command -v bc &>/dev/null; then
                offset_ms=$(echo "scale=0; ${offset_ntpq} / 1" | bc 2>/dev/null)
            else
                offset_ms=$(awk "BEGIN {printf \"%d\", ${offset_ntpq}}")
            fi
        else
            synchronise=0
        fi
    fi
fi

# --- Méthode 3 : timedatectl (systemd) ---
if [[ -z "${offset_ms}" ]] && command -v timedatectl &>/dev/null; then
    methode="timedatectl"
    sortie_tdc=$(timeout "${TIMEOUT}" timedatectl show 2>/dev/null || timeout "${TIMEOUT}" timedatectl status 2>/dev/null)
    code_tdc=$?

    if [[ "${code_tdc}" -eq 124 ]]; then
        echo "UNKNOWN - Timeout dépassé lors de l'exécution de 'timedatectl'"
        exit "${UNKNOWN}"
    fi

    if echo "${sortie_tdc}" | grep -qi 'NTPSynchronized=yes\|synchronized: yes'; then
        synchronise=1
        methode="timedatectl"
        # timedatectl ne fournit pas l'offset directement, on le met à 0
        offset_ms=0
        stratum="N/A"
    else
        synchronise=0
    fi
fi

# --- Aucune méthode disponible ---
if [[ -z "${methode}" ]]; then
    echo "UNKNOWN - Aucun outil NTP détecté (chronyc, ntpq, timedatectl)"
    exit "${UNKNOWN}"
fi

# --- Vérification de la synchronisation ---
if [[ "${synchronise}" -eq 0 ]]; then
    echo "CRITICAL - NTP non synchronisé (méthode: ${methode}) | 'offset_ms'=0;${seuil_warning};${seuil_critical} 'stratum'=0"
    exit "${CRITICAL}"
fi

# --- Valeur par défaut si offset non récupéré ---
if [[ -z "${offset_ms}" ]]; then
    offset_ms=0
fi
if [[ -z "${stratum}" ]]; then
    stratum=0
fi

# --- Perfdata ---
# timedatectl ne donne pas le stratum : « N/A » est refusé comme perfdata par l'agent CMA
perfdata="'offset_ms'=${offset_ms};${seuil_warning};${seuil_critical};0;"
if [[ "${stratum}" =~ ^[0-9]+$ ]]; then
    perfdata+=" 'stratum'=${stratum}"
fi

# --- Évaluation des seuils ---
if [[ "${offset_ms}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - Décalage NTP trop élevé : ${offset_ms}ms (>= ${seuil_critical}ms) [méthode: ${methode}] | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${offset_ms}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - Décalage NTP important : ${offset_ms}ms (>= ${seuil_warning}ms) [méthode: ${methode}] | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - NTP synchronisé, offset : ${offset_ms}ms, stratum : ${stratum} [méthode: ${methode}] | ${perfdata}"
    exit "${OK}"
fi
