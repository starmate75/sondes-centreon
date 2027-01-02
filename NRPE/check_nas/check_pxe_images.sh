#!/usr/bin/env bash
# =============================================================================
# NOM         : check_pxe_images.sh
# DESCRIPTION : Vérifie que les images du serveur PXE sont à jour : lit l'état
#               écrit par maj_images.sh à chaque passage et alerte dès qu'une
#               image a une version plus récente publiée (CRITICAL), qu'une
#               mise à jour a échoué, ou que l'état n'est plus rafraîchi.
# USAGE       : check_pxe_images.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               [-e <familles_exclues>] [-w <heures>] [-c <heures>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   maj_images.sh compare chaque jour les images du serveur PXE aux dernières
#   versions publiées et applique seul les versions mineures. Ce qu'il ne peut
#   pas appliquer (nouvelle version d'une famille suivie à la main, échec de
#   téléchargement ou de préparation) resterait sinon enfoui dans un mail.
#   Une image en retard = une installation qui partira avec des failles
#   corrigées depuis : c'est un CRITICAL.
#
#   Codes d'état écrits par maj_images.sh pour chaque famille :
#     a_jour / mis_a_jour / non_suivi   -> OK
#     retard / echec                    -> CRITICAL
#     majeure (nouvelle version majeure publiée, intégration manuelle)
#     inconnu (page amont illisible)    -> WARNING
#   Les familles exclues (-e, par défaut « windows » : ISO fournies à la main)
#   ne sont jamais évaluées.
#
#   Un état trop ancien signale que maj_images.sh ne tourne plus : l'état n'est
#   alors plus une preuve de fraîcheur (seuils -w/-c en heures).
# =============================================================================
# CÔTÉ NAS (prérequis) :
#
#   Le collecteur /volume1/docker/_scripts/collecteur_supervision.sh doit
#   accepter le mot-clé « pxe-images », qui renvoie le fichier d'état :
#     genere=<epoch>
#     image=<famille>|<code>|<en place>|<disponible>|<message>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur PXE du NAS principal, état rafraîchi chaque jour :
#   ./check_pxe_images.sh -N 192.0.2.198 -w 30 -c 54
#
#   Exclure aussi Hiren's :
#   ./check_pxe_images.sh -N 192.0.2.198 -e windows,hirens
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pxe_images.sh -N $HOSTADDRESS$ -e $_SERVICEEXCLUSIONS$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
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
EXCLUSIONS="windows"
WARN=30
CRIT=54

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>] [-e <familles_exclues>] [-w <h>] [-c <h>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  NAS hébergeant le serveur PXE (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -e  Familles exclues, séparées par des virgules (défaut: ${EXCLUSIONS})"
    echo "  -w  Âge de l'état au-delà duquel WARNING, en heures (défaut: ${WARN})"
    echo "  -c  Âge de l'état au-delà duquel CRITICAL, en heures (défaut: ${CRIT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:e:w:c:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        e) EXCLUSIONS="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }
[[ "${WARN}" =~ ^[0-9]+$ && "${CRIT}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuils numériques attendus (-w/-c)"; exit $UNKNOWN; }

ETAT=$(timeout 45 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" pxe-images 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - État des images introuvable sur ${NAS} (collecteur ou maj_images.sh jamais passé ?)"; exit $UNKNOWN; }

GENERE=$(echo "${ETAT}" | awk -F= '$1 == "genere" { print $2; exit }')
[[ "${GENERE}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Horodatage de l'état illisible"; exit $UNKNOWN; }
AGE_H=$(( ( $(date +%s) - GENERE ) / 3600 ))

EN_RETARD=""
EN_ECHEC=""
MAJEURES=""
INCONNUES=""
NB_A_JOUR=0
NB_EVALUEES=0

while IFS='|' read -r famille code en_place disponible message; do
    [[ -z "${famille}" ]] && continue
    # Familles exclues (ISO fournies à la main)
    if [[ ",${EXCLUSIONS}," == *",${famille},"* ]]; then
        continue
    fi
    [[ "${code}" == "non_suivi" ]] && continue
    NB_EVALUEES=$(( NB_EVALUEES + 1 ))
    case "${code}" in
        a_jour|mis_a_jour) NB_A_JOUR=$(( NB_A_JOUR + 1 )) ;;
        retard)  EN_RETARD="${EN_RETARD}${famille}(${en_place} -> ${disponible}) " ;;
        echec)   EN_ECHEC="${EN_ECHEC}${famille}(${disponible}) " ;;
        majeure) NB_A_JOUR=$(( NB_A_JOUR + 1 )); MAJEURES="${MAJEURES}${famille} " ;;
        *)       INCONNUES="${INCONNUES}${famille} " ;;
    esac
done < <(echo "${ETAT}" | sed -n 's/^image=//p')

NB_RETARD=$(echo "${EN_RETARD}${EN_ECHEC}" | wc -w)
PERFDATA="'images_a_jour'=${NB_A_JOUR} 'images_evaluees'=${NB_EVALUEES} 'images_en_retard'=${NB_RETARD};0;0;0 'age_etat'=${AGE_H}h;${WARN};${CRIT};0"

[[ "${NB_EVALUEES}" -eq 0 ]] && { echo "UNKNOWN - Aucune image évaluée dans l'état | ${PERFDATA}"; exit $UNKNOWN; }

if [[ -n "${EN_RETARD}" || -n "${EN_ECHEC}" || "${AGE_H}" -ge "${CRIT}" ]]; then
    SORTIE="CRITICAL - ${NB_A_JOUR}/${NB_EVALUEES} image(s) à jour"
    [[ -n "${EN_RETARD}" ]] && SORTIE="${SORTIE} - en retard : ${EN_RETARD% }"
    [[ -n "${EN_ECHEC}" ]] && SORTIE="${SORTIE} - mise à jour en échec : ${EN_ECHEC% }"
    [[ "${AGE_H}" -ge "${CRIT}" ]] && SORTIE="${SORTIE} - état vieux de ${AGE_H}h (maj_images.sh ne tourne plus ?)"
    echo "$(echo "${SORTIE}" | cut -c1-400) | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ -n "${MAJEURES}" || -n "${INCONNUES}" || "${AGE_H}" -ge "${WARN}" ]]; then
    SORTIE="WARNING - ${NB_A_JOUR}/${NB_EVALUEES} image(s) à jour"
    [[ -n "${MAJEURES}" ]] && SORTIE="${SORTIE} - nouvelle version majeure publiée : ${MAJEURES% }"
    [[ -n "${INCONNUES}" ]] && SORTIE="${SORTIE} - version amont illisible : ${INCONNUES% }"
    [[ "${AGE_H}" -ge "${WARN}" ]] && SORTIE="${SORTIE} - état vieux de ${AGE_H}h"
    echo "$(echo "${SORTIE}" | cut -c1-400) | ${PERFDATA}"
    exit $WARNING
fi

echo "OK - ${NB_A_JOUR}/${NB_EVALUEES} image(s) du serveur PXE à jour (état de ${AGE_H}h, exclues : ${EXCLUSIONS}) | ${PERFDATA}"
exit $OK
