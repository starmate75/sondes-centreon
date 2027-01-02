#!/usr/bin/env bash
# =============================================================================
# NOM         : check_fraicheur_sauvegarde.sh
# DESCRIPTION : Vérifie qu'une sauvegarde récente et de taille plausible existe
#               bien dans un répertoire
# USAGE       : check_fraicheur_sauvegarde.sh -d <repertoire> [-p <motif>]
#               [-w <warn_h>] [-c <crit_h>] [-m <taille_mini_Mo>] [-N <hote_distant>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   À ne pas confondre avec check_age_fichiers.sh, qui traque les fichiers
#   STAGNANTS (trop vieux, non traités) : la logique est ici inverse. On
#   surveille la sauvegarde la PLUS RÉCENTE, et l'on alerte si elle est trop
#   ancienne — signe que la tâche de sauvegarde ne s'exécute plus.
#
#   Une rétention de quelques jours laisse toujours des fichiers anciens dans
#   le répertoire : les compter serait un faux positif permanent.
#
#   La taille est contrôlée en complément : une sauvegarde interrompue laisse
#   un fichier tronqué, présent et récent, mais inutilisable. Sans ce contrôle,
#   la panne resterait invisible jusqu'au jour de la restauration.
# =============================================================================
# CONFIGURATION :
#
#   Le répertoire doit être lisible par l'utilisateur exécutant la sonde
#   (centreon-engine pour un contrôle local depuis le poller). Si le
#   répertoire est dans un home en 700, donner la traversée au groupe :
#     chmod g+x /home/<utilisateur>
#   Cela autorise l'accès aux chemins connus sans permettre de lister le home
#   ni de lire les fichiers protégés en 600.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sauvegarde quotidienne, alerte si rien de neuf depuis 26 h :
#   ./check_fraicheur_sauvegarde.sh -d /home/centreon/sauv_mysql -p "*.sql.gz" -w 26 -c 50
#
#   Copie distante sur le NAS, via le collecteur (le répertoire est défini côté NAS) :
#   ./check_fraicheur_sauvegarde.sh -N 192.0.2.198 -w 26 -c 50 -m 80
#
#   Avec taille minimale attendue de 50 Mo :
#   ./check_fraicheur_sauvegarde.sh -d /sauvegardes -p "*.tar.gz" -w 26 -c 50 -m 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_fraicheur_sauvegarde.sh -d $_SERVICEREPERTOIRE$ -p $_SERVICEMOTIF$ -m $_SERVICETAILLEMINI$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

# Valeurs par défaut
REPERTOIRE=""
MOTIF="*"
NAS=""
USER_SSH="supervision"
PORT_SSH=22
QUESTION="sauvegarde"
WARN=26
CRIT=50
TAILLE_MINI=0

usage() {
    echo "Usage: ${PROGNAME} -d <repertoire> [-p <motif>] [-w <warn_h>] [-c <crit_h>]"
    echo "       [-m <taille_mini_Mo>] [-h]"
    echo ""
    echo "Options:"
    echo "  -d  Répertoire des sauvegardes (obligatoire)"
    echo "  -p  Motif des fichiers (défaut: ${MOTIF})"
    echo "  -w  Seuil WARNING en heures depuis la dernière sauvegarde (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL en heures depuis la dernière sauvegarde (défaut: ${CRIT})"
    echo "  -m  Taille minimale attendue en Mo, 0 pour ne pas vérifier (défaut: ${TAILLE_MINI})"
    echo "  -N  Hôte distant interrogé via le collecteur (défaut: contrôle local)"
    echo "  -u  Utilisateur SSH pour le mode distant (défaut: ${USER_SSH})"
    echo "  -S  Port SSH pour le mode distant (défaut: ${PORT_SSH})"
    echo "  -q  Question posée au collecteur en mode distant (défaut: ${QUESTION}, ex. sauvegarde-authentik)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "d:p:w:c:m:N:u:S:q:h" opt; do
    case "${opt}" in
        d) REPERTOIRE="${OPTARG}" ;;
        p) MOTIF="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        m) TAILLE_MINI="${OPTARG}" ;;
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        q) QUESTION="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ -n "${NAS}" ]]; then
    # Mode distant : le collecteur renvoie « <horodatage> <taille> <chemin> »,
    # suivi pour certaines questions du nombre de sauvegardes conservées
    DISTANT=$(ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
        -p "${PORT_SSH}" "${USER_SSH}@${NAS}" "${QUESTION}" 2>/dev/null)
    if [[ -z "${DISTANT}" ]]; then
        echo "CRITICAL - Aucune sauvegarde distante sur ${NAS} (ou collecteur injoignable) | 'age_heures'=0;${WARN};${CRIT};0 'taille'=0MB"
        exit $CRITICAL
    fi
    HORODATAGE=$(echo "${DISTANT}" | awk '{print $1}')
    TAILLE_MO=$(( $(echo "${DISTANT}" | awk '{print $2}') / 1048576 ))
    NOM=$(basename "$(echo "${DISTANT}" | awk '{print $3}')")
    NB_TOTAL=$(echo "${DISTANT}" | awk '{print ($4 ~ /^[0-9]+$/) ? $4 : 1}')
    AGE_H=$(( ( $(date +%s) - HORODATAGE ) / 3600 ))
else
    [[ -z "${REPERTOIRE}" ]] && { echo "UNKNOWN - Répertoire manquant (-d)"; exit $UNKNOWN; }
    [[ -d "${REPERTOIRE}" ]] || { echo "UNKNOWN - Répertoire inexistant ou illisible : ${REPERTOIRE}"; exit $UNKNOWN; }

    # Fichier le plus récent correspondant au motif
    DERNIER=$(find "${REPERTOIRE}" -maxdepth 1 -type f -name "${MOTIF}" -printf '%T@ %p\n' 2>/dev/null \
              | sort -rn | head -1)

    if [[ -z "${DERNIER}" ]]; then
        echo "CRITICAL - Aucune sauvegarde correspondant à « ${MOTIF} » dans ${REPERTOIRE} | 'age_heures'=0;${WARN};${CRIT};0 'taille'=0MB"
        exit $CRITICAL
    fi

    HORODATAGE=${DERNIER%% *}
    FICHIER=${DERNIER#* }
    NOM=$(basename "${FICHIER}")

    AGE_H=$(( ( $(date +%s) - ${HORODATAGE%.*} ) / 3600 ))
    TAILLE_MO=$(( $(stat -c %s "${FICHIER}" 2>/dev/null || echo 0) / 1048576 ))
    NB_TOTAL=$(find "${REPERTOIRE}" -maxdepth 1 -type f -name "${MOTIF}" 2>/dev/null | wc -l)
fi

PERFDATA="'age_heures'=${AGE_H};${WARN};${CRIT};0 'taille'=${TAILLE_MO}MB;${TAILLE_MINI};;0 'nb_sauvegardes'=${NB_TOTAL}"

if [[ "${AGE_H}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Dernière sauvegarde vieille de ${AGE_H}h (${NOM}) : la tâche ne s'exécute plus | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${TAILLE_MINI}" -gt 0 ]] && [[ "${TAILLE_MO}" -lt "${TAILLE_MINI}" ]]; then
    echo "CRITICAL - Dernière sauvegarde tronquée : ${TAILLE_MO} Mo au lieu de ${TAILLE_MINI} Mo attendus (${NOM}) | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${AGE_H}" -ge "${WARN}" ]]; then
    echo "WARNING - Dernière sauvegarde vieille de ${AGE_H}h (${NOM}, ${TAILLE_MO} Mo) | ${PERFDATA}"
    exit $WARNING
fi

echo "OK - Sauvegarde de ${AGE_H}h, ${TAILLE_MO} Mo (${NOM}), ${NB_TOTAL} conservée(s) | ${PERFDATA}"
exit $OK
