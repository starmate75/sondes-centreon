#!/usr/bin/env bash
# =============================================================================
# NOM         : check_mailq_postfix.sh
# DESCRIPTION : Vérifie le nombre de mails en attente dans la queue Postfix
# USAGE       : check_mailq_postfix.sh [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES    :
#   check_mailq_postfix.sh
#   check_mailq_postfix.sh -w 50 -c 200
#   check_mailq_postfix.sh -w 100 -c 500 -t 15
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (warn=50, crit=200) :
#   ./check_mailq_postfix.sh
#
#   Avec seuils personnalisés :
#   ./check_mailq_postfix.sh -w 50 -c 200 -t 15
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_mailq_postfix.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_mailq_postfix]=/usr/lib/nagios/plugins/check_mailq_postfix.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_mailq_postfix -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_mailq_postfix : /usr/lib/nagios/plugins/check_mailq_postfix.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_mailq_postfix!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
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
seuil_warning=50
seuil_critical=200

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo "  -w  Seuil WARNING sur le nombre de mails en queue (défaut: 50)"
    echo "  -c  Seuil CRITICAL sur le nombre de mails en queue (défaut: 200)"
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
    echo "UNKNOWN - Le seuil WARNING (${seuil_warning}) doit être inférieur au seuil CRITICAL (${seuil_critical})"
    exit "${UNKNOWN}"
fi

# --- Détection de la commande disponible ---
commande_mailq=""
if command -v postqueue &>/dev/null; then
    commande_mailq="postqueue"
elif command -v mailq &>/dev/null; then
    commande_mailq="mailq"
else
    echo "UNKNOWN - Ni 'postqueue' ni 'mailq' n'est disponible — Postfix est-il installé ?"
    exit "${UNKNOWN}"
fi

# --- Récupération de la queue ---
if [[ "${commande_mailq}" == "postqueue" ]]; then
    # postqueue -p : liste tous les mails, -f flush la queue
    sortie_queue=$(timeout "${TIMEOUT}" postqueue -p 2>/dev/null)
    code_retour=$?
else
    # mailq : liste standard compatible POSIX
    sortie_queue=$(timeout "${TIMEOUT}" mailq 2>/dev/null)
    code_retour=$?
fi

if [[ "${code_retour}" -eq 124 ]]; then
    echo "UNKNOWN - Timeout dépassé (${TIMEOUT}s) lors de l'interrogation de la queue"
    exit "${UNKNOWN}"
fi

if [[ "${code_retour}" -ne 0 ]]; then
    echo "UNKNOWN - Erreur lors de l'interrogation de la queue (code: ${code_retour})"
    exit "${UNKNOWN}"
fi

# --- Comptage des mails en queue ---
nb_mails=0

# Méthode 1 : ligne de résumé Postfix "Mail queue is empty" ou "-- X Kbytes in N Requests."
if echo "${sortie_queue}" | grep -qi 'Mail queue is empty\|file d.*attente.*vide'; then
    nb_mails=0
elif echo "${sortie_queue}" | grep -q 'Kbytes in [0-9]* Request'; then
    # Format : "-- 123 Kbytes in 42 Requests."
    nb_mails=$(echo "${sortie_queue}" | grep -oE '[0-9]+ Request' | grep -oE '^[0-9]+')
else
    # Méthode 2 : comptage des lignes d'ID de message Postfix
    # Les IDs Postfix commencent par une séquence hexadécimale
    nb_mails=$(echo "${sortie_queue}" | grep -cE '^[A-F0-9]{10,}|^[0-9A-F]{9,}[*!]?\s' 2>/dev/null || echo "0")
fi

# Valeur par défaut si vide
nb_mails="${nb_mails:-0}"

# --- Perfdata ---
perfdata="'mails_queue'=${nb_mails};${seuil_warning};${seuil_critical};0;"

# --- Évaluation des seuils ---
if [[ "${nb_mails}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - ${nb_mails} mail(s) en attente dans la queue Postfix (>= ${seuil_critical}) | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${nb_mails}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - ${nb_mails} mail(s) en attente dans la queue Postfix (>= ${seuil_warning}) | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - ${nb_mails} mail(s) en attente dans la queue Postfix | ${perfdata}"
    exit "${OK}"
fi
