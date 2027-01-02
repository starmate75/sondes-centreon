#!/usr/bin/env bash
# =============================================================================
# NOM         : check_pxe_securite.sh
# DESCRIPTION : Vérifie les deux points faibles assumés du serveur PXE : le
#               compte SMB pxe-lecture (mot de passe lisible sur le LAN) doit
#               rester cantonné en lecture seule au partage « pxe », et les
#               clés SSH du PXE doivent garder leurs restrictions (commande
#               forcée, source).
# USAGE       : check_pxe_securite.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               [-p <partage_pxe>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   L'installation de Windows par le réseau monte le partage « pxe » avec un
#   compte dédié dont le mot de passe figure dans un script servi en HTTP : tout
#   le LAN peut le lire. C'est acceptable tant que ce compte ne voit QUE les
#   ISO. Or un partage créé plus tard n'a aucune règle pour lui et peut lui être
#   ouvert par défaut via le groupe « users » : la sonde exige un refus explicite
#   sur chaque partage autre que « pxe », et une lecture seule sur « pxe ».
#
#   De même, deux clés SSH ont été ajoutées au compte supervision du NAS :
#   - la clé du kit postinstall (servie aux installateurs) n'a le droit que
#     d'exporter le kit : commande forcée « tar », restrict, source LAN ;
#   - la clé du conteneur pxe-outils n'est acceptée que depuis le NAS lui-même.
#   Une restriction disparue transformerait ces clés en accès complet au NAS.
#
#   CRITICAL : partage accessible (règle absente, autorisation ou écriture),
#              compte ajouté à un groupe, restriction de clé disparue.
#   WARNING  : clé du PXE absente (fonction cassée, pas de faille).
# =============================================================================
# CÔTÉ NAS (prérequis) :
#
#   Le collecteur /volume1/docker/_scripts/collecteur_supervision.sh doit
#   accepter le mot-clé « pxe-securite ».
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   ./check_pxe_securite.sh -N 192.0.2.198
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pxe_securite.sh -N $HOSTADDRESS$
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
PARTAGE_PXE="pxe"

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>] [-p <partage_pxe>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  NAS hébergeant le serveur PXE (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -p  Seul partage autorisé au compte pxe-lecture (défaut: ${PARTAGE_PXE})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:p:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        p) PARTAGE_PXE="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }

ETAT=$(timeout 45 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" pxe-securite 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (mot-clé pxe-securite absent ?)"; exit $UNKNOWN; }

CRITIQUES=""
ALERTES=""
NB_PARTAGES=0
NB_REFUSES=0
NB_INDISPONIBLES=0

# Droits du compte sur chaque partage
while IFS= read -r ligne; do
    partage="${ligne%%=*}"; partage="${partage#partage_}"
    droit="${ligne#*=}"
    NB_PARTAGES=$(( NB_PARTAGES + 1 ))
    if [[ "${droit}" == "indisponible" ]]; then
        NB_INDISPONIBLES=$(( NB_INDISPONIBLES + 1 ))
        continue
    fi
    if [[ "${partage}" == "${PARTAGE_PXE}" ]]; then
        # Lecture seule attendue : aucun droit d'écriture (w, p, d, D, A, W, C, o)
        case "${droit}" in
            liste:RO) ;;
            user:pxe-lecture:allow:*)
                perms="${droit##*:}"
                [[ "${perms}" =~ [wpdDAWCo] ]] && CRITIQUES="${CRITIQUES}écriture autorisée sur ${partage} (${perms}), "
                ;;
            *) ALERTES="${ALERTES}accès au partage ${partage} perdu (${droit}) : installation Windows cassée, " ;;
        esac
        continue
    fi
    case "${droit}" in
        user:pxe-lecture:deny:*|liste:Deny) NB_REFUSES=$(( NB_REFUSES + 1 )) ;;
        *) CRITIQUES="${CRITIQUES}partage ${partage} non fermé au compte (${droit}), " ;;
    esac
done < <(echo "${ETAT}" | grep '^partage_')

[[ "${NB_PARTAGES}" -eq 0 ]] && { echo "UNKNOWN - Aucun partage remonté par le collecteur"; exit $UNKNOWN; }

GROUPES=$(echo "${ETAT}" | sed -n 's/^groupes_pxe_lecture=//p')
if [[ -z "${GROUPES}" ]]; then
    CRITIQUES="${CRITIQUES}compte pxe-lecture introuvable, "
elif [[ "${GROUPES}" != "users" ]]; then
    CRITIQUES="${CRITIQUES}compte pxe-lecture membre de groupes supplémentaires (${GROUPES}), "
fi

# Clés SSH du PXE : présence et restrictions
nb_kit=$(echo "${ETAT}" | grep -c '^cle_kit=')
nb_outils=$(echo "${ETAT}" | grep -c '^cle_outils=')
[[ "${nb_kit}" -gt 1 ]] && CRITIQUES="${CRITIQUES}clé du kit présente ${nb_kit} fois, "
[[ "${nb_outils}" -gt 1 ]] && CRITIQUES="${CRITIQUES}clé pxe-outils présente ${nb_outils} fois, "
[[ "${nb_kit}" -eq 0 ]] && ALERTES="${ALERTES}clé du kit absente (installation automatique cassée), "
[[ "${nb_outils}" -eq 0 ]] && ALERTES="${ALERTES}clé pxe-outils absente (mises à jour automatiques cassées), "

while IFS= read -r options; do
    [[ "${options}" == *'command="tar '* ]] || CRITIQUES="${CRITIQUES}clé du kit sans commande forcée, "
    [[ "${options}" == *restrict* ]] || CRITIQUES="${CRITIQUES}clé du kit sans « restrict », "
    [[ "${options}" == *'from="'* ]] || CRITIQUES="${CRITIQUES}clé du kit sans restriction de source, "
done < <(echo "${ETAT}" | sed -n 's/^cle_kit=//p')

while IFS= read -r options; do
    [[ "${options}" == *'from="'* ]] || CRITIQUES="${CRITIQUES}clé pxe-outils sans restriction de source, "
done < <(echo "${ETAT}" | sed -n 's/^cle_outils=//p')

PERFDATA="'partages'=${NB_PARTAGES} 'partages_refuses'=${NB_REFUSES} 'partages_indisponibles'=${NB_INDISPONIBLES}"

if [[ -n "${CRITIQUES}" ]]; then
    SORTIE="CRITICAL - Sécurité PXE : ${CRITIQUES%, }"
    [[ -n "${ALERTES}" ]] && SORTIE="${SORTIE} ; aussi : ${ALERTES%, }"
    echo "$(echo "${SORTIE}" | cut -c1-400) | ${PERFDATA}"
    exit $CRITICAL
fi
if [[ -n "${ALERTES}" ]]; then
    echo "$(echo "WARNING - Sécurité PXE : ${ALERTES%, }" | cut -c1-400) | ${PERFDATA}"
    exit $WARNING
fi
echo "OK - Compte pxe-lecture cantonné à « ${PARTAGE_PXE} » en lecture seule (${NB_REFUSES} partage(s) refusé(s)), clés SSH du PXE restreintes | ${PERFDATA}"
exit $OK
