#!/usr/bin/env bash
# =============================================================================
# NOM         : check_pxe_statistiques.sh
# DESCRIPTION : Remonte l'usage du serveur PXE hébergé sur le NAS, sans seuil :
#               démarrages réseau des dernières 24 h (UEFI et BIOS), requêtes
#               HTTP, place occupée par les images et nombre d'entrées.
# USAGE       : check_pxe_statistiques.sh -N <hote_nas> [-u <user_ssh>]
#               [-S <port_ssh>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Sonde de métrologie : elle ne lève aucune alerte (sauf collecteur
#   injoignable), mais trace dans les graphes Centreon combien de machines
#   démarrent en réseau et comment grossit l'espace des images — utile pour
#   dimensionner le partage et repérer une machine qui boucle en PXE (pic de
#   démarrages).
#
#   Un démarrage UEFI est compté à chaque menu GRUB servi en TFTP, un démarrage
#   BIOS à chaque iPXE (undionly.0) servi.
# =============================================================================
# CÔTÉ NAS (prérequis) :
#
#   Le collecteur /volume1/docker/_scripts/collecteur_supervision.sh doit
#   accepter le mot-clé « pxe-stats ».
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   ./check_pxe_statistiques.sh -N 192.0.2.198
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pxe_statistiques.sh -N $HOSTADDRESS$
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

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  NAS hébergeant le serveur PXE (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }

ETAT=$(timeout 45 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" pxe-stats 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (mot-clé pxe-stats absent ?)"; exit $UNKNOWN; }

# Valeur numérique d'une clé (0 si absente ou illisible)
valeur() {
    local v
    v=$(echo "${ETAT}" | awk -F= -v c="$1" '$1 == c { print $2; exit }')
    [[ "${v}" =~ ^[0-9]+$ ]] && echo "${v}" || echo 0
}

UEFI=$(valeur demarrages_uefi_24h)
BIOS=$(valeur demarrages_bios_24h)
HTTP=$(valeur requetes_http_24h)
TAILLE_KO=$(valeur taille_ko)
IMAGES=$(valeur images)
TAILLE_GO=$(awk -v k="${TAILLE_KO}" 'BEGIN { printf "%.1f", k / 1048576 }')
TAILLE_OCTETS=$(( TAILLE_KO * 1024 ))

PERFDATA="'demarrages_uefi_24h'=${UEFI} 'demarrages_bios_24h'=${BIOS} 'requetes_http_24h'=${HTTP} 'taille_images'=${TAILLE_OCTETS}B;;;0 'entrees'=${IMAGES}"

echo "OK - Serveur PXE : $(( UEFI + BIOS )) démarrage(s) réseau sur 24 h (UEFI ${UEFI}, BIOS ${BIOS}), ${IMAGES} entrée(s), ${TAILLE_GO} Go d'images | ${PERFDATA}"
exit $OK
