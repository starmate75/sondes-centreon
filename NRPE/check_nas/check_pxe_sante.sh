#!/usr/bin/env bash
# =============================================================================
# NOM         : check_pxe_sante.sh
# DESCRIPTION : Contrôle la santé interne du serveur PXE hébergé sur le NAS :
#               conteneurs dnsmasq et nginx, écoutes DHCP/TFTP/HTTP/NFS, export
#               NFS, règle de pare-feu DHCP, cohérence catalogue / images
#               préparées, clé de signature, dernier passage de maj_images.sh
#               et occupation du volume.
# USAGE       : check_pxe_sante.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               [-w <pct>] [-c <pct>] [-a <heures>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.4
# MODIF       : 1.4 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   check_pxe_disponibilite.sh voit le serveur de l'extérieur, mais ne peut pas
#   tester le proxyDHCP sans émettre une diffusion sur le LAN. Or c'est la
#   brique la plus fragile : un DISCOVER DHCP arrive en source 0.0.0.0 et DSM
#   le rejette sans la règle dédiée du pare-feu, qu'une republication UPnP
#   peut réécrire. Cette sonde vérifie donc côté NAS tout ce qui fait qu'une
#   machine démarre réellement en PXE.
#
#   CRITICAL : conteneur arrêté, port non écouté (67, 69, 4011, 8069, 2049),
#              export NFS absent, règle DHCP absente, clé de signature absente.
#   WARNING  : entrée du catalogue non préparée (absente du menu), noyau dont
#              la signature par la clé PXE a échoué (pas de Secure Boot),
#              configuration du NAS différente du dépôt git (pxe.sh -d), erreur au
#              dernier passage de maj_images.sh ou passage trop ancien (-a),
#              occupation du volume au-delà de -w (CRITICAL au-delà de -c).
# =============================================================================
# CÔTÉ NAS (prérequis) :
#
#   Le collecteur /volume1/docker/_scripts/collecteur_supervision.sh doit
#   accepter le mot-clé « pxe-sante » (lignes clé=valeur).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur PXE du NAS principal :
#   ./check_pxe_sante.sh -N 192.0.2.198 -w 90 -c 95 -a 30
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pxe_sante.sh -N $HOSTADDRESS$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$ -a $_SERVICEAGEMAX$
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
WARN=90
CRIT=95
AGE_MAX=30

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>] [-w <pct>] [-c <pct>] [-a <h>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  NAS hébergeant le serveur PXE (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -w  Occupation du volume WARNING en % (défaut: ${WARN})"
    echo "  -c  Occupation du volume CRITICAL en % (défaut: ${CRIT})"
    echo "  -a  Âge maximal du dernier passage de maj_images.sh en heures (défaut: ${AGE_MAX})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:w:c:a:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        a) AGE_MAX="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }
for valeur in "${WARN}" "${CRIT}" "${AGE_MAX}"; do
    [[ "${valeur}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuil numérique attendu : ${valeur}"; exit $UNKNOWN; }
done

ETAT=$(timeout 45 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" pxe-sante 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (mot-clé pxe-sante absent ?)"; exit $UNKNOWN; }

# Valeur d'une clé (première occurrence)
valeur() { echo "${ETAT}" | awk -F= -v c="$1" '$1 == c { sub(/^[^=]*=/, ""); print; exit }'; }

CRITIQUES=""
ALERTES=""
REDEMARRAGES=0

# Conteneurs : « état|nombre de redémarrages »
while IFS= read -r ligne; do
    nom="${ligne%%=*}"; nom="${nom#conteneur_}"
    etat="${ligne#*=}"
    if [[ "${etat%%|*}" != "running" ]]; then
        etat_court="${etat%%|*}"
        CRITIQUES="${CRITIQUES}conteneur ${nom} ${etat_court:-absent}, "
    fi
    [[ "${etat##*|}" =~ ^[0-9]+$ ]] && REDEMARRAGES=$(( REDEMARRAGES + ${etat##*|} ))
done < <(echo "${ETAT}" | grep '^conteneur_')

for ecoute in udp_67 udp_69 udp_4011 tcp_8069 tcp_2049; do
    n=$(valeur "ecoute_${ecoute}")
    [[ "${n}" =~ ^[0-9]+$ && "${n}" -gt 0 ]] || CRITIQUES="${CRITIQUES}port ${ecoute/_/ } non écouté, "
done

[[ "$(valeur export_nfs)" =~ ^[1-9] ]] || CRITIQUES="${CRITIQUES}export NFS absent, "
[[ "$(valeur regle_dhcp)" =~ ^[1-9] ]] || CRITIQUES="${CRITIQUES}règle de pare-feu DHCP (UDP 67) absente, "
[[ "$(valeur cle_signature)" == "ok" ]] || CRITIQUES="${CRITIQUES}clé de signature PXE absente, "

NON_PREPAREES=$(echo "${ETAT}" | sed -n 's/^non_preparee=//p' | tr '\n' ' ')
NB_NON_PREPAREES=$(echo "${NON_PREPAREES}" | wc -w)
[[ "${NB_NON_PREPAREES}" -gt 0 ]] && ALERTES="${ALERTES}absente(s) du menu : ${NON_PREPAREES% }, "
# Noyau non signé par la clé PXE : l'entrée ne démarre plus sous Secure Boot (X1)
NON_SIGNES=$(echo "${ETAT}" | sed -n 's/^non_signe=//p' | tr '\n' ' ')
NB_NON_SIGNES=$(echo "${NON_SIGNES}" | wc -w)
[[ "${NB_NON_SIGNES}" -gt 0 ]] && ALERTES="${ALERTES}noyau non signé (pas de Secure Boot) : ${NON_SIGNES% }, "
# Le dépôt git est la seule source de la configuration (déployée par pxe.sh -d)
ECARTS=$(echo "${ETAT}" | sed -n 's/^ecart_config=//p' | tr '\n' ' ')
NB_ECARTS=$(echo "${ECARTS}" | wc -w)
[[ "${NB_ECARTS}" -gt 0 ]] && ALERTES="${ALERTES}configuration différente du dépôt git (pxe.sh -d) : ${ECARTS% }, "
ENTREES=$(valeur entrees_catalogue)
[[ "${ENTREES}" =~ ^[0-9]+$ ]] || ENTREES=0

PASSAGE=$(valeur dernier_passage)
AGE_PASSAGE=0
if [[ "${PASSAGE}" == "absent" || -z "${PASSAGE}" ]]; then
    ALERTES="${ALERTES}aucun passage de maj_images.sh journalisé, "
else
    horodatage="${PASSAGE%%|*}"
    erreurs="${PASSAGE##*|}"
    if [[ "${horodatage}" =~ ^[0-9]+$ ]]; then
        AGE_PASSAGE=$(( ( $(date +%s) - horodatage ) / 3600 ))
        [[ "${AGE_PASSAGE}" -ge "${AGE_MAX}" ]] && ALERTES="${ALERTES}dernier passage de maj_images.sh il y a ${AGE_PASSAGE}h, "
    fi
    [[ "${erreurs}" =~ ^[0-9]+$ && "${erreurs}" -gt 0 ]] && ALERTES="${ALERTES}${erreurs} erreur(s) au dernier passage de maj_images.sh, "
fi

OCCUPATION=$(valeur occupation_volume)
[[ "${OCCUPATION}" =~ ^[0-9]+$ ]] || OCCUPATION=0
if [[ "${OCCUPATION}" -ge "${CRIT}" ]]; then
    CRITIQUES="${CRITIQUES}volume1 plein à ${OCCUPATION}%, "
elif [[ "${OCCUPATION}" -ge "${WARN}" ]]; then
    ALERTES="${ALERTES}volume1 occupé à ${OCCUPATION}%, "
fi

PERFDATA="'occupation_volume'=${OCCUPATION}%;${WARN};${CRIT};0;100 'entrees_catalogue'=${ENTREES} 'non_preparees'=${NB_NON_PREPAREES};0;0;0 'noyaux_non_signes'=${NB_NON_SIGNES};0;0;0 'age_dernier_passage'=${AGE_PASSAGE}h;${AGE_MAX};;0 'redemarrages_conteneurs'=${REDEMARRAGES} 'ecarts_config'=${NB_ECARTS};0;;0"

if [[ -n "${CRITIQUES}" ]]; then
    SORTIE="CRITICAL - Serveur PXE : ${CRITIQUES%, }"
    [[ -n "${ALERTES}" ]] && SORTIE="${SORTIE} ; aussi : ${ALERTES%, }"
    echo "$(echo "${SORTIE}" | cut -c1-400) | ${PERFDATA}"
    exit $CRITICAL
fi
if [[ -n "${ALERTES}" ]]; then
    echo "$(echo "WARNING - Serveur PXE : ${ALERTES%, }" | cut -c1-400) | ${PERFDATA}"
    exit $WARNING
fi
echo "OK - Serveur PXE sain : conteneurs actifs, DHCP/TFTP/HTTP/NFS en écoute, règle DHCP en place, ${ENTREES} entrée(s) prêtes, dernier passage il y a ${AGE_PASSAGE}h | ${PERFDATA}"
exit $OK
