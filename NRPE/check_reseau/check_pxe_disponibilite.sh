#!/usr/bin/env bash
# =============================================================================
# NOM         : check_pxe_disponibilite.sh
# DESCRIPTION : Vérifie qu'un serveur PXE répond comme le ferait une machine
#               qui démarre sur le réseau : chargeur UEFI et menu servis en
#               TFTP, menu et images servis en HTTP, export NFS joignable.
#               Remonte le temps de chaque étape.
# USAGE       : check_pxe_disponibilite.sh -H <host> [-b <fichier_tftp>]
#               [-m <fichier_menu>] [-p <port_http>] [-n <port_nfs>]
#               [-w <ms>] [-c <ms>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Un serveur PXE est indisponible dès qu'UNE des briques de la chaîne de
#   démarrage manque : le firmware récupère son chargeur en TFTP, GRUB lit son
#   menu en TFTP puis charge noyaux et initrd en HTTP, et les systèmes live
#   montent leur racine en NFS. Un simple test de port ne suffit pas : un
#   dnsmasq démarré sans sa racine TFTP répond, mais ne sert aucun fichier.
#   La sonde télécharge donc réellement les fichiers qu'un client demanderait.
#
#   La réponse DHCP (proxyDHCP) ne se teste pas depuis un poller sans émettre
#   une diffusion sur le LAN : elle est couverte côté serveur par
#   check_pxe_sante.sh (écoute des ports 67/4011 et règle de pare-feu).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur PXE du NAS (chargeur shim en TFTP, menu GRUB, HTTP sur 8069) :
#   ./check_pxe_disponibilite.sh -H 192.0.2.198 -p 8069
#
#   Seuils de temps plus stricts (chaîne complète en ms) :
#   ./check_pxe_disponibilite.sh -H 192.0.2.198 -p 8069 -w 3000 -c 8000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pxe_disponibilite.sh -H $HOSTADDRESS$ -p $_SERVICEPORTHTTP$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

readonly PROGNAME="${0##*/}"

# Valeurs par défaut
HOTE=""
FICHIER_TFTP="bootx64.efi"
FICHIER_MENU="grub/grub.cfg"
PORT_HTTP=8069
CHEMIN_HTTP="/tftp/grub/grub.cfg"
PORT_NFS=2049
WARN=3000
CRIT=10000
TIMEOUT=15

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-b <fichier_tftp>] [-m <fichier_menu>] [-p <port_http>] [-n <port_nfs>] [-w <ms>] [-c <ms>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Serveur PXE (obligatoire)"
    echo "  -b  Chargeur récupéré en TFTP par le firmware (défaut: ${FICHIER_TFTP})"
    echo "  -m  Menu lu en TFTP par le chargeur (défaut: ${FICHIER_MENU})"
    echo "  -p  Port HTTP des images (défaut: ${PORT_HTTP}, 0 pour ne pas tester)"
    echo "  -u  Chemin HTTP à télécharger (défaut: ${CHEMIN_HTTP})"
    echo "  -n  Port NFS (défaut: ${PORT_NFS}, 0 pour ne pas tester)"
    echo "  -w  Seuil WARNING sur le temps total en ms (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL sur le temps total en ms (défaut: ${CRIT})"
    echo "  -t  Timeout par étape en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:b:m:p:u:n:w:c:t:h" opt; do
    case "${opt}" in
        H) HOTE="${OPTARG}" ;;
        b) FICHIER_TFTP="${OPTARG}" ;;
        m) FICHIER_MENU="${OPTARG}" ;;
        p) PORT_HTTP="${OPTARG}" ;;
        u) CHEMIN_HTTP="${OPTARG}" ;;
        n) PORT_NFS="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${HOTE}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl absent du poller"; exit $UNKNOWN; }
for valeur in "${PORT_HTTP}" "${PORT_NFS}" "${WARN}" "${CRIT}" "${TIMEOUT}"; do
    [[ "${valeur}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur numérique attendue : ${valeur}"; exit $UNKNOWN; }
done

ECHECS=""
PERFDATA=""
TOTAL_MS=0

# Télécharge une URL ; ajoute l'étape aux échecs ou au perfdata. Taille nulle = échec
# (un serveur TFTP sans racine répond, mais ne sert rien)
tester_url() {
    local nom="$1" url="$2" mesure code taille temps ms
    mesure=$(curl -s --max-time "${TIMEOUT}" -o /dev/null -w '%{http_code} %{size_download} %{time_total}' "${url}" 2>/dev/null)
    code="${mesure%% *}"
    taille=$(echo "${mesure}" | awk '{print $2}')
    temps=$(echo "${mesure}" | awk '{print $3}')
    ms=$(awk -v t="${temps:-0}" 'BEGIN { printf "%d", t * 1000 }')
    if [[ -z "${taille}" || "${taille}" == "0" ]] || { [[ "${url}" == http* ]] && [[ "${code}" != "200" ]]; }; then
        ECHECS="${ECHECS}${nom} "
        return
    fi
    TOTAL_MS=$(( TOTAL_MS + ms ))
    PERFDATA="${PERFDATA} '${nom}'=${ms}ms"
}

tester_url "tftp_chargeur" "tftp://${HOTE}/${FICHIER_TFTP}"
tester_url "tftp_menu" "tftp://${HOTE}/${FICHIER_MENU}"
[[ "${PORT_HTTP}" -ne 0 ]] && tester_url "http_menu" "http://${HOTE}:${PORT_HTTP}${CHEMIN_HTTP}"

if [[ "${PORT_NFS}" -ne 0 ]]; then
    debut=$(date +%s%N)
    if timeout "${TIMEOUT}" bash -c "echo > /dev/tcp/${HOTE}/${PORT_NFS}" 2>/dev/null; then
        ms=$(( ( $(date +%s%N) - debut ) / 1000000 ))
        TOTAL_MS=$(( TOTAL_MS + ms ))
        PERFDATA="${PERFDATA} 'nfs'=${ms}ms"
    else
        ECHECS="${ECHECS}nfs "
    fi
fi

PERFDATA="'total'=${TOTAL_MS}ms;${WARN};${CRIT};0${PERFDATA}"

if [[ -n "${ECHECS}" ]]; then
    echo "CRITICAL - Serveur PXE ${HOTE} indisponible : échec ${ECHECS% } | ${PERFDATA}"
    exit $CRITICAL
fi
if [[ "${TOTAL_MS}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - Serveur PXE ${HOTE} très lent : ${TOTAL_MS} ms pour la chaîne de démarrage | ${PERFDATA}"
    exit $CRITICAL
fi
if [[ "${TOTAL_MS}" -ge "${WARN}" ]]; then
    echo "WARNING - Serveur PXE ${HOTE} lent : ${TOTAL_MS} ms pour la chaîne de démarrage | ${PERFDATA}"
    exit $WARNING
fi
echo "OK - Serveur PXE ${HOTE} disponible : TFTP, HTTP et NFS répondent (${TOTAL_MS} ms) | ${PERFDATA}"
exit $OK
