#!/usr/bin/env bash
# =============================================================================
# NOM         : check_fstrim.sh
# DESCRIPTION : Vérifie la date du dernier TRIM SSD via journalctl (fstrim.service)
# USAGE       : check_fstrim.sh [-w <warn_jours>] [-c <crit_jours>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (7j / 14j) :
#   ./check_fstrim.sh
#
#   Avec seuils plus stricts :
#   ./check_fstrim.sh -w 3 -c 7
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_fstrim.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_fstrim]=/usr/lib/nagios/plugins/check_fstrim.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_fstrim -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_fstrim : /usr/lib/nagios/plugins/check_fstrim.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_fstrim!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
# fstrim.timer est hebdomadaire : à 7 jours, l'alerte tomberait juste avant chaque passage
WARN_JOURS=8
readonly DELAI=12
CRIT_JOURS=14

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-w <warn_jours>] [-c <crit_jours>]"
    echo "  -w  Seuil WARNING en jours depuis le dernier TRIM (défaut: ${WARN_JOURS})"
    echo "  -c  Seuil CRITICAL en jours depuis le dernier TRIM (défaut: ${CRIT_JOURS})"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "w:c:h" opt; do
    case "${opt}" in
        w) WARN_JOURS="${OPTARG}" ;;
        c) CRIT_JOURS="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# Vérifier la cohérence des seuils
if [[ ${WARN_JOURS} -ge ${CRIT_JOURS} ]]; then
    echo "UNKNOWN - Le seuil WARNING (${WARN_JOURS}j) doit être inférieur au seuil CRITICAL (${CRIT_JOURS}j)"
    exit "${UNKNOWN}"
fi

# Vérifier si journalctl est disponible (systemd)
if ! command -v journalctl &>/dev/null; then
    echo "UNKNOWN - Commande 'journalctl' introuvable. Systemd est-il présent ?"
    exit "${UNKNOWN}"
fi

# Chercher le dernier succès de fstrim.service dans le journal
# On cherche les lignes avec "trimmed" ou "Successful"
derniere_entree=$(timeout "${DELAI}" journalctl -u fstrim.service --no-pager -q \
    -o short-iso 2>/dev/null | tail -20 | grep -iE "trimmed|Successful|fstrim" | tail -1)

# Si aucune entrée n'est trouvée via fstrim.service, chercher les appels directs à fstrim
if [[ -z "${derniere_entree}" ]]; then
    derniere_entree=$(timeout "${DELAI}" journalctl -t fstrim --no-pager -q -o short-iso 2>/dev/null | tail -1)
fi

if [[ -z "${derniere_entree}" ]]; then
    # Vérifier si le service fstrim.timer est activé
    if [[ -z "$(timeout "${DELAI}" journalctl -q -n 1 --no-pager _PID=1 2>/dev/null)" ]]; then
        echo "UNKNOWN - Journal illisible par $(id -un) (groupe systemd-journal requis)"
    elif timeout "${DELAI}" systemctl is-enabled fstrim.timer &>/dev/null; then
        echo "WARNING - fstrim.timer est activé mais aucun TRIM enregistré dans les journaux"
        exit "${WARNING}"
    else
        echo "UNKNOWN - Aucun enregistrement de TRIM trouvé dans journalctl (fstrim.timer désactivé ?)"
    fi
    exit "${UNKNOWN}"
fi

# Extraire la date du dernier TRIM (format ISO: 2026-05-18T10:30:00+0200)
date_trim_str=$(echo "${derniere_entree}" | awk '{print $1}' | head -1)

# Convertir la date en timestamp unix
date_trim_ts=$(date -d "${date_trim_str}" +%s 2>/dev/null)

if [[ -z "${date_trim_ts}" ]] || [[ "${date_trim_ts}" == "0" ]]; then
    echo "UNKNOWN - Impossible de parser la date du dernier TRIM : '${date_trim_str}'"
    exit "${UNKNOWN}"
fi

# Calculer l'âge en jours
maintenant=$(date +%s)
age_secondes=$(( maintenant - date_trim_ts ))
age_jours=$(( age_secondes / 86400 ))

# Évaluation des seuils
if [[ ${age_jours} -ge ${CRIT_JOURS} ]]; then
    echo "CRITICAL - Dernier TRIM SSD il y a ${age_jours} jours (${date_trim_str}) | 'age_trim_jours'=${age_jours};${WARN_JOURS};${CRIT_JOURS}"
    exit "${CRITICAL}"
elif [[ ${age_jours} -ge ${WARN_JOURS} ]]; then
    echo "WARNING - Dernier TRIM SSD il y a ${age_jours} jours (${date_trim_str}) | 'age_trim_jours'=${age_jours};${WARN_JOURS};${CRIT_JOURS}"
    exit "${WARNING}"
else
    echo "OK - Dernier TRIM SSD il y a ${age_jours} jour(s) (${date_trim_str}) | 'age_trim_jours'=${age_jours};${WARN_JOURS};${CRIT_JOURS}"
    exit "${OK}"
fi
