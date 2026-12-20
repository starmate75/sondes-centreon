#!/usr/bin/env bash
# =============================================================================
# NOM         : check_sendgrid_quota.sh
# DESCRIPTION : Vérifie les quotas d'envoi de l'API SendGrid v3
# USAGE       : check_sendgrid_quota.sh [-k <api_key>] [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# =============================================================================
# CONFIGURATION DES CREDENTIALS :
#
#   Fichier : /etc/centreon/sendgrid_credentials.conf
#   Format  :
#     SENDGRID_API_KEY="SG.xxxxxxxxxxxxxxxx"
#
#   Créer le fichier :
#     sudo bash -c 'cat > /etc/centreon/sendgrid_credentials.conf << EOF
#     SENDGRID_API_KEY="SG.votre_cle_api_ici"
#     EOF'
#     sudo chmod 640 /etc/centreon/sendgrid_credentials.conf
#     sudo chown root:centreon-engine /etc/centreon/sendgrid_credentials.conf
#
#   La clé API peut aussi être passée en option : -k
#   Les options de ligne de commande ont priorité sur le fichier.
#
# PRÉREQUIS   : curl, jq
# =============================================================================
# EXEMPLES    :
#   check_sendgrid_quota.sh -k "SG.xxxxx" -w 1000 -c 100
#   check_sendgrid_quota.sh -w 500 -c 50
#   check_sendgrid_quota.sh -t 20
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec clé API en ligne de commande :
#   ./check_sendgrid_quota.sh -k "SG.xxxxx" -w 1000 -c 100
#
#   Avec credentials via fichier :
#   ./check_sendgrid_quota.sh -w 500 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sendgrid_quota.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_sendgrid_quota]=/usr/lib/nagios/plugins/check_sendgrid_quota.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_sendgrid_quota -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_sendgrid_quota : /usr/lib/nagios/plugins/check_sendgrid_quota.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_sendgrid_quota!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Constantes ---
readonly CREDENTIALS_FILE="/etc/centreon/sendgrid_credentials.conf"
readonly SENDGRID_API_URL="https://api.sendgrid.com/v3/user/credits"

# --- Valeurs par défaut ---
TIMEOUT=15
api_key=""
seuil_warning=1000
seuil_critical=100

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-k <api_key>] [-w <remaining_warn>] [-c <remaining_crit>] [-t <timeout>]"
    echo "  -k  Clé API SendGrid (optionnel, ou via ${CREDENTIALS_FILE})"
    echo "  -w  Seuil WARNING : crédits restants (défaut: 1000)"
    echo "  -c  Seuil CRITICAL : crédits restants (défaut: 100)"
    echo "  -t  Timeout en secondes (défaut: 15)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "k:w:c:t:h" opt; do
    case "${opt}" in
        k) api_key="${OPTARG}" ;;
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

# --- Vérification des dépendances ---
if ! command -v curl &>/dev/null; then
    echo "UNKNOWN - Commande 'curl' introuvable"
    exit "${UNKNOWN}"
fi

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - Commande 'jq' introuvable — installer jq"
    exit "${UNKNOWN}"
fi

# --- Chargement de la clé API depuis le fichier si non fournie en option ---
if [[ -z "${api_key}" ]]; then
    if [[ -f "${CREDENTIALS_FILE}" ]]; then
        api_key_fichier=$(grep '^SENDGRID_API_KEY=' "${CREDENTIALS_FILE}" | cut -d'"' -f2 | head -1)
        api_key="${api_key_fichier}"
    fi
fi

if [[ -z "${api_key}" ]]; then
    echo "UNKNOWN - Clé API SendGrid manquante — utiliser -k ou créer ${CREDENTIALS_FILE}"
    exit "${UNKNOWN}"
fi

# --- Appel de l'API SendGrid ---
reponse_api=$(timeout "${TIMEOUT}" curl -s \
    -H "Authorization: Bearer ${api_key}" \
    -H "Content-Type: application/json" \
    --connect-timeout "${TIMEOUT}" \
    "${SENDGRID_API_URL}" 2>/dev/null)
code_curl=$?

if [[ "${code_curl}" -eq 124 ]]; then
    echo "CRITICAL - Timeout dépassé (${TIMEOUT}s) lors de l'appel à l'API SendGrid | 'credits_remaining'=0;${seuil_warning};${seuil_critical} 'credits_used'=0 'credits_total'=0"
    exit "${CRITICAL}"
fi

if [[ -z "${reponse_api}" ]]; then
    echo "CRITICAL - Aucune réponse de l'API SendGrid | 'credits_remaining'=0;${seuil_warning};${seuil_critical} 'credits_used'=0 'credits_total'=0"
    exit "${CRITICAL}"
fi

# --- Vérification des erreurs API ---
erreur_api=$(echo "${reponse_api}" | jq -r '.errors[0].message // empty' 2>/dev/null)
if [[ -n "${erreur_api}" ]]; then
    echo "UNKNOWN - Erreur API SendGrid : ${erreur_api} | 'credits_remaining'=0;${seuil_warning};${seuil_critical} 'credits_used'=0 'credits_total'=0"
    exit "${UNKNOWN}"
fi

# Vérification du code d'erreur HTTP (via champ errors ou status)
code_erreur=$(echo "${reponse_api}" | jq -r '.status // empty' 2>/dev/null)
if [[ -n "${code_erreur}" ]] && [[ "${code_erreur}" != "null" ]]; then
    echo "UNKNOWN - Erreur API SendGrid (statut: ${code_erreur}) — Vérifier la clé API | 'credits_remaining'=0;${seuil_warning};${seuil_critical} 'credits_used'=0 'credits_total'=0"
    exit "${UNKNOWN}"
fi

# --- Extraction des données ---
credits_remaining=$(echo "${reponse_api}" | jq -r '.remain // .remaining // 0' 2>/dev/null)
credits_used=$(echo "${reponse_api}" | jq -r '.used // 0' 2>/dev/null)
credits_total=$(echo "${reponse_api}" | jq -r '.total // 0' 2>/dev/null)
periode=$(echo "${reponse_api}" | jq -r '.reset_frequency // .period // "inconnu"' 2>/dev/null)

# Valeurs par défaut si null
credits_remaining="${credits_remaining:-0}"
credits_used="${credits_used:-0}"
credits_total="${credits_total:-0}"

# Suppression des éventuels "null"
[[ "${credits_remaining}" == "null" ]] && credits_remaining=0
[[ "${credits_used}" == "null" ]] && credits_used=0
[[ "${credits_total}" == "null" ]] && credits_total=0

# --- Perfdata ---
perfdata="'credits_remaining'=${credits_remaining};${seuil_warning};${seuil_critical};0;${credits_total} 'credits_used'=${credits_used} 'credits_total'=${credits_total}"

# --- Évaluation des seuils ---
if [[ "${credits_remaining}" -le "${seuil_critical}" ]]; then
    echo "CRITICAL - Crédits SendGrid critiques : ${credits_remaining} restants / ${credits_total} (utilisés: ${credits_used}, période: ${periode}) | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${credits_remaining}" -le "${seuil_warning}" ]]; then
    echo "WARNING - Crédits SendGrid faibles : ${credits_remaining} restants / ${credits_total} (utilisés: ${credits_used}, période: ${periode}) | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Crédits SendGrid : ${credits_remaining} restants / ${credits_total} (utilisés: ${credits_used}, période: ${periode}) | ${perfdata}"
    exit "${OK}"
fi
