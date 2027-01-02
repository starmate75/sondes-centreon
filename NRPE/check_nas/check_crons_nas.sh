#!/usr/bin/env bash
# =============================================================================
# NOM         : check_crons_nas.sh
# DESCRIPTION : Vérifie que les tâches planifiées d'un NAS Synology s'exécutent
#               toujours et sans erreur, via la fraîcheur de leur journal et le
#               nombre d'erreurs qu'il contient
# USAGE       : check_crons_nas.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               [-w <warn_h>] [-c <crit_h>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Une tâche planifiée qui cesse de s'exécuter ne produit AUCUN signal : pas
#   d'erreur, pas d'alerte, juste un silence qu'on ne remarque que le jour où
#   l'on cherche son résultat. Mises à jour d'images Docker, rattrapage des
#   téléchargements : la panne peut durer des mois.
#
#   Contrôler la seule fraîcheur du journal ne suffit pas : une tâche peut
#   partir à l'heure chaque nuit et échouer à chaque fois. C'est exactement ce
#   qu'a fait maj_images_docker_nas 9 nuits sur 11, sans alerte, la sonde la
#   voyant « à jour ». Le collecteur remonte donc aussi le nombre d'erreurs du
#   dernier journal, et cette panne silencieuse déclenche désormais un WARNING.
#
#   Les tâches surveillées sont définies dans le collecteur, côté NAS, et non
#   dans la sonde : ajouter une tâche ne demande donc pas de la redéployer.
# =============================================================================
# CONFIGURATION :
#
#   Accès en lecture via une clé SSH VERROUILLÉE sur
#   collecteur_supervision.sh, dont la fiche détaille la mise en place.
#   Sur le NAS, dans ~/.ssh/authorized_keys :
#
#   command="/volume1/docker/_scripts/collecteur_supervision.sh",
#   no-agent-forwarding,no-port-forwarding,no-pty,no-user-rc,
#   no-X11-forwarding ssh-ed25519 AAAA... centreon-engine@centreon
#
#   Le mot-clé « crons » renvoie une ligne <tache>=<horodatage>|<erreurs>,
#   ou <tache>=absent. Le format sans le champ « erreurs » (collecteur
#   antérieur à la 1.3) reste accepté : seule la fraîcheur est alors jugée.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tâches quotidiennes, alerte si rien depuis 26 h :
#   ./check_crons_nas.sh -N 192.0.2.198 -w 26 -c 50
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_crons_nas.sh -N $HOSTADDRESS$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

# Valeurs par défaut
NAS=""
USER_SSH="supervision"
PORT_SSH=22
WARN=26
CRIT=50

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>] [-w <warn_h>] [-c <crit_h>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  Hôte hébergeant les tâches (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -w  Seuil WARNING en heures depuis la dernière exécution (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL en heures depuis la dernière exécution (défaut: ${CRIT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:w:c:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }

ETAT=$(timeout 45 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" crons 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (clé SSH verrouillée absente ?)"; exit $UNKNOWN; }

MAINTENANT=$(date +%s)
EN_RETARD=""
ABSENTES=""
EN_ERREUR=""
NB_OK=0
NB_TOTAL=0
NB_ERREURS=0
PLUS_ANCIENNE=0

while IFS= read -r ligne; do
    [[ -z "${ligne}" ]] && continue
    tache="${ligne%%=*}"
    valeur="${ligne#*=}"
    NB_TOTAL=$(( NB_TOTAL + 1 ))

    if [[ "${valeur}" == "absent" ]]; then
        ABSENTES="${ABSENTES}${tache} "
        continue
    fi

    # Format « horodatage|erreurs » depuis le collecteur 1.3. L'ancien format
    # sans le second champ reste accepté : une tâche exécutée à l'heure mais
    # échouée était invisible, mais un collecteur plus ancien ne doit pas pour
    # autant faire tomber la sonde en UNKNOWN.
    horodatage="${valeur%%|*}"
    if [[ "${valeur}" == *"|"* ]]; then
        erreurs="${valeur##*|}"
    else
        erreurs=""
    fi
    [[ "${horodatage}" =~ ^[0-9]+$ ]] || { ABSENTES="${ABSENTES}${tache} "; continue; }

    age_h=$(( ( MAINTENANT - horodatage ) / 3600 ))
    [[ "${age_h}" -gt "${PLUS_ANCIENNE}" ]] && PLUS_ANCIENNE="${age_h}"

    if [[ "${erreurs}" =~ ^[0-9]+$ ]] && [[ "${erreurs}" -gt 0 ]]; then
        EN_ERREUR="${EN_ERREUR}${tache}(${erreurs}) "
        NB_ERREURS=$(( NB_ERREURS + erreurs ))
    fi

    if [[ "${age_h}" -ge "${WARN}" ]]; then
        EN_RETARD="${EN_RETARD}${tache}(${age_h}h) "
    else
        NB_OK=$(( NB_OK + 1 ))
    fi
done <<< "${ETAT}"

PERFDATA="'taches_a_jour'=${NB_OK} 'taches_totales'=${NB_TOTAL} 'retard_max'=${PLUS_ANCIENNE};${WARN};${CRIT};0 'erreurs_journal'=${NB_ERREURS}"

if [[ "${NB_TOTAL}" -eq 0 ]]; then
    echo "UNKNOWN - Aucune tâche déclarée dans le collecteur | ${PERFDATA}"
    exit $UNKNOWN
fi

if [[ -n "${ABSENTES}" ]] || [[ "${PLUS_ANCIENNE}" -ge "${CRIT}" ]]; then
    SORTIE="CRITICAL - ${NB_OK}/${NB_TOTAL} tâche(s) à jour"
    [[ -n "${ABSENTES}"  ]] && SORTIE="${SORTIE} - sans journal : ${ABSENTES% }"
    [[ -n "${EN_RETARD}" ]] && SORTIE="${SORTIE} - en retard : ${EN_RETARD% }"
    [[ -n "${EN_ERREUR}" ]] && SORTIE="${SORTIE} - en erreur : ${EN_ERREUR% }"
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
fi

# Une tâche qui tourne à l'heure mais échoue est une panne silencieuse : elle
# doit alerter au même titre qu'une tâche qui ne tourne plus.
if [[ -n "${EN_ERREUR}" ]] || [[ -n "${EN_RETARD}" ]]; then
    SORTIE="WARNING - ${NB_OK}/${NB_TOTAL} tâche(s) à jour"
    [[ -n "${EN_ERREUR}" ]] && SORTIE="${SORTIE} - erreur(s) au dernier passage : ${EN_ERREUR% }"
    [[ -n "${EN_RETARD}" ]] && SORTIE="${SORTIE} - en retard : ${EN_RETARD% }"
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $WARNING
fi

echo "OK - ${NB_TOTAL} tâche(s) planifiée(s) exécutée(s) récemment sans erreur (retard maximal : ${PLUS_ANCIENNE}h) | ${PERFDATA}"
exit $OK
