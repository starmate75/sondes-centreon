#!/usr/bin/env bash
# =============================================================================
# NOM         : check_pxe_menu.sh
# DESCRIPTION : Vérifie que chaque fichier cité par les menus d'un serveur PXE
#               (menu GRUB, scripts iPXE UEFI et BIOS, thème) est réellement
#               servi en HTTP : noyaux, initrd, chargeurs EFI, images WIM,
#               ISO, polices et descriptions.
# USAGE       : check_pxe_menu.sh -H <host> [-p <port_http>] [-m <chemin_menu>]
#               [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Le menu PXE est généré, les images sont mises à jour et purgées chaque jour
#   par un script. Une purge trop large, une extraction incomplète ou un fichier
#   renommé laissent une entrée qui s'affiche normalement dans le menu mais
#   échoue au moment de démarrer — ce qu'on ne découvre que devant la machine à
#   réinstaller. La sonde lit donc les menus comme le ferait un client et
#   demande chaque fichier cité au serveur HTTP (requête HEAD : rien n'est
#   téléchargé).
#
#   CRITICAL : au moins un fichier cité est introuvable (404…) ou le menu
#              lui-même ne peut être lu.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur PXE du NAS (menu GRUB servi en HTTP sur 8069) :
#   ./check_pxe_menu.sh -H 192.0.2.198 -p 8069
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_pxe_menu.sh -H $HOSTADDRESS$ -p $_SERVICEPORTHTTP$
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
PORT_HTTP=8069
CHEMIN_MENU="/tftp/grub/grub.cfg"
MENU_BIOS="/boot/ipxe/menu-pcbios.ipxe"
TIMEOUT=10

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-p <port_http>] [-m <chemin_menu>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Serveur PXE (obligatoire)"
    echo "  -p  Port HTTP (défaut: ${PORT_HTTP})"
    echo "  -m  Chemin HTTP du menu GRUB (défaut: ${CHEMIN_MENU})"
    echo "  -t  Timeout par requête en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:p:m:t:h" opt; do
    case "${opt}" in
        H) HOTE="${OPTARG}" ;;
        p) PORT_HTTP="${OPTARG}" ;;
        m) CHEMIN_MENU="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${HOTE}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl absent du poller"; exit $UNKNOWN; }

readonly BASE="http://${HOTE}:${PORT_HTTP}"
DEBUT=$(date +%s)

MENU=$(curl -fsS --max-time "${TIMEOUT}" "${BASE}${CHEMIN_MENU}" 2>/dev/null)
[[ -z "${MENU}" ]] && { echo "CRITICAL - Menu PXE illisible : ${BASE}${CHEMIN_MENU}"; exit $CRITICAL; }

# Chemins cités par le menu GRUB (racine = serveur HTTP) :
#   linux /x … ; initrd /a /b … ; chainloader /x ; loadfont|cat|set theme=$srv/x
CHEMINS=$(echo "${MENU}" | awk '
    $1 == "linux" || $1 == "chainloader" { if ($2 ~ /^\//) print $2 }
    $1 == "initrd" { for (i = 2; i <= NF; i++) if ($i ~ /^\//) print $i }
    { for (i = 1; i <= NF; i++) if ($i ~ /^\$srv\//) { c = $i; sub(/^\$srv/, "", c); print c } }
    $1 == "set" && $2 ~ /^theme=\$srv\// { c = $2; sub(/^theme=\$srv/, "", c); print c }')

# Scripts iPXE : un par image Windows PE (chainloader /boot/ipxe/<id>.efi) et menu BIOS
SCRIPTS=$(echo "${CHEMINS}" | sed -n 's|^\(/boot/ipxe/[^/]*\)\.efi$|\1.ipxe|p' | grep -v '/ipxe\.ipxe$')
SCRIPTS="${SCRIPTS}"$'\n'"${MENU_BIOS}"
while IFS= read -r script; do
    [[ -z "${script}" ]] && continue
    CHEMINS="${CHEMINS}"$'\n'"${script}"
    contenu=$(curl -fsS --max-time "${TIMEOUT}" "${BASE}${script}" 2>/dev/null) || continue
    # kernel/initrd/sanboot ${srv}/x : chemins servis par le même serveur
    CHEMINS="${CHEMINS}"$'\n'"$(echo "${contenu}" | grep -oE '\$\{srv\}/[^ ]+' | sed 's|^\${srv}||')"
done <<< "${SCRIPTS}"

MANQUANTS=""
NB=0
while IFS= read -r chemin; do
    [[ -z "${chemin}" ]] && continue
    NB=$(( NB + 1 ))
    code=$(curl -s -o /dev/null -I --max-time "${TIMEOUT}" -w '%{http_code}' "${BASE}${chemin}" 2>/dev/null)
    [[ "${code}" == "200" ]] || MANQUANTS="${MANQUANTS}${chemin}(${code:-000}) "
done < <(echo "${CHEMINS}" | sort -u)

DUREE=$(( $(date +%s) - DEBUT ))
NB_MANQUANTS=$(echo "${MANQUANTS}" | wc -w)
PERFDATA="'fichiers_cites'=${NB} 'fichiers_manquants'=${NB_MANQUANTS};0;0;0 'duree'=${DUREE}s"

[[ "${NB}" -eq 0 ]] && { echo "UNKNOWN - Aucun fichier trouvé dans le menu | ${PERFDATA}"; exit $UNKNOWN; }

if [[ -n "${MANQUANTS}" ]]; then
    echo "$(echo "CRITICAL - ${NB_MANQUANTS}/${NB} fichier(s) du menu PXE introuvable(s) : ${MANQUANTS% }" | cut -c1-400) | ${PERFDATA}"
    exit $CRITICAL
fi
echo "OK - Les ${NB} fichiers cités par les menus PXE sont servis | ${PERFDATA}"
exit $OK
