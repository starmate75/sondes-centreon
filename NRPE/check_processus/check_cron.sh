#!/usr/bin/env bash
# =============================================================================
# NOM         : check_cron.sh
# DESCRIPTION : Vérifie la fraîcheur d'un fichier marqueur laissé par une tâche cron
# USAGE       : check_cron.sh -f <fichier_marqueur> [-s <chaine>] [-w <warn_min>] [-c <crit_min>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-05-19
# =============================================================================
# MISE EN PLACE DU FICHIER MARQUEUR DANS LE SCRIPT SUPERVISÉ :
#
#   À la fin de votre script cron, ajouter :
#
#   # Succès : mettre à jour le fichier marqueur
#   echo "SUCCESS - $(date '+%Y-%m-%d %H:%M:%S')" > /var/run/mon_script.marker
#
#   En cas d'erreur dans le script, ne pas toucher au fichier marqueur
#   (ou écrire "FAILURE") — la sonde détectera l'absence de mise à jour.
#
#   Puis superviser avec :
#   ./check_cron.sh -f /var/run/mon_script.marker -s "SUCCESS" -w 60 -c 120
# =============================================================================
# OPTIONS :
#   -f <fichier>   Chemin du fichier marqueur (obligatoire)
#   -s <chaine>    Chaîne attendue dans le fichier (ex: SUCCESS) — optionnel
#   -w <minutes>   Seuil WARNING si fichier plus vieux que X minutes (défaut: 60)
#   -c <minutes>   Seuil CRITICAL si fichier plus vieux que X minutes (défaut: 120)
#   -h             Aide
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification simple (fraîcheur uniquement) :
#   ./check_cron.sh -f /var/run/backup_mysql.marker -w 25 -c 49
#
#   Avec vérification du contenu (recommandé) :
#   ./check_cron.sh -f /var/run/backup_mysql.marker -s "SUCCESS" -w 25 -c 49
#
#   Tâche quotidienne (seuils en heures x 60) :
#   ./check_cron.sh -f /var/run/rapport_journalier.marker -w 1500 -c 1560
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cron.sh -f $_SERVICEMARKERFILE$$ -s "SUCCESS" -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_cron]=/usr/lib/nagios/plugins/check_cron.sh -f $ARG1$ -s "SUCCESS" -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_cron -a $_SERVICEMARKERFILE$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_cron : /usr/lib/nagios/plugins/check_cron.sh -f $ARG1$ -s "SUCCESS" -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_cron!$_SERVICEMARKERFILE$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Valeurs par défaut (en minutes)
WARN=60
CRIT=120
fichier_marqueur=""
chaine_attendue=""

# Affichage de l'aide
afficher_aide() {
    echo "Usage: $(basename "$0") -f <fichier_marqueur> [-s <chaine>] [-w <warn_min>] [-c <crit_min>]"
    echo ""
    echo "Options :"
    echo "  -f <fichier>  Chemin du fichier marqueur à vérifier (obligatoire)"
    echo "  -s <chaine>   Chaîne attendue dans le fichier (ex: SUCCESS)"
    echo "  -w <minutes>  Seuil warning en minutes depuis la dernière modification (défaut: 60)"
    echo "  -c <minutes>  Seuil critical en minutes (défaut: 120)"
    echo "  -h            Afficher cette aide"
    echo ""
    echo "Exemples :"
    echo "  $(basename "$0") -f /var/run/mon_script.marker -s SUCCESS -w 30 -c 60"
    echo ""
    echo "Note : La tâche cron doit écrire ce fichier à chaque exécution réussie."
    echo "       Exemple : echo \"SUCCESS - \$(date)\" > /var/run/mon_script.marker"
}

# Parsing des options
while getopts "f:s:w:c:h" opt; do
    case $opt in
        f) fichier_marqueur="$OPTARG" ;;
        s) chaine_attendue="$OPTARG" ;;
        w) WARN="$OPTARG" ;;
        c) CRIT="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -$OPTARG"; exit $UNKNOWN ;;
    esac
done

# Vérification des paramètres obligatoires
if [[ -z "${fichier_marqueur}" ]]; then
    echo "UNKNOWN - Le chemin du fichier marqueur est obligatoire (-f)"
    exit $UNKNOWN
fi

# Vérification de la cohérence des seuils
if [[ "${WARN}" -ge "${CRIT}" ]]; then
    echo "UNKNOWN - Le seuil warning (${WARN} min) doit être inférieur au seuil critical (${CRIT} min)"
    exit $UNKNOWN
fi

# CRITICAL si le fichier est absent
if [[ ! -e "${fichier_marqueur}" ]]; then
    perfdata="'age_minutes'=U;${WARN};${CRIT}"
    echo "CRITICAL - Fichier marqueur absent : '${fichier_marqueur}'"
    echo "CRITICAL - Pour le créer, ajouter en fin de script cron :"
    echo "CRITICAL -   echo \"SUCCESS - \$(date '+%Y-%m-%d %H:%M:%S')\" > ${fichier_marqueur}"
    exit $CRITICAL
fi

# Vérification que le fichier est lisible
if [[ ! -r "${fichier_marqueur}" ]]; then
    echo "UNKNOWN - Impossible de lire le fichier marqueur : '${fichier_marqueur}'"
    exit $UNKNOWN
fi

# Vérification du contenu si -s fourni
if [[ -n "${chaine_attendue}" ]]; then
    if ! grep -q "${chaine_attendue}" "${fichier_marqueur}" 2>/dev/null; then
        contenu=$(head -1 "${fichier_marqueur}" 2>/dev/null | cut -c1-80)
        perfdata="'age_minutes'=U;${WARN};${CRIT}"
        echo "CRITICAL - Chaîne '${chaine_attendue}' absente du fichier marqueur (contenu: '${contenu:-vide}') | ${perfdata}"
        exit $CRITICAL
    fi
fi

# Récupération du timestamp de dernière modification (secondes epoch)
ts_modif=$(stat -c %Y "${fichier_marqueur}" 2>/dev/null) || true

if [[ -z "${ts_modif}" ]]; then
    echo "UNKNOWN - Impossible de lire la date de modification de '${fichier_marqueur}'"
    exit $UNKNOWN
fi

# Calcul de l'âge en secondes puis en minutes
maintenant=$(date +%s)
age_s=$(( maintenant - ts_modif ))
age_minutes=$(( age_s / 60 ))

# Construction des données de performance
perfdata="'age_minutes'=${age_minutes};${WARN};${CRIT}"

# Formatage de l'âge lisible
if [[ "${age_minutes}" -ge 60 ]]; then
    heures=$(( age_minutes / 60 ))
    minutes=$(( age_minutes % 60 ))
    age_lisible="${heures}h ${minutes}min"
else
    age_lisible="${age_minutes} min"
fi

# Message complémentaire sur le contenu vérifié
if [[ -n "${chaine_attendue}" ]]; then
    detail=" (contenu '${chaine_attendue}' confirmé)"
else
    detail=""
fi

# Évaluation du résultat
if [[ "${age_minutes}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Fichier marqueur '$(basename "${fichier_marqueur}")' trop ancien : ${age_lisible} (seuil: ${CRIT} min)${detail} | ${perfdata}"
    exit $CRITICAL
elif [[ "${age_minutes}" -ge "${WARN}" ]]; then
    echo "WARNING - Fichier marqueur '$(basename "${fichier_marqueur}")' vieillissant : ${age_lisible} (seuil: ${WARN} min)${detail} | ${perfdata}"
    exit $WARNING
else
    echo "OK - Fichier marqueur '$(basename "${fichier_marqueur}")' à jour : dernière modification il y a ${age_lisible}${detail} | ${perfdata}"
    exit $OK
fi
