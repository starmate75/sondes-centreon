#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_usb_presence.sh
# Description : Vérifie que des périphériques USB indispensables (clé de
#               licence, modem, lecteur, adaptateur série) sont toujours
#               branchés
# Version     : 1.1
# Modif       : 1.1 : tableau des états renommé, il masquait une variable
# Usage       : ./check_usb_presence.sh [-u <valeur>] [-v <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une clé de licence retirée pour dépanner un voisin, un adaptateur série qui
# se déconnecte la nuit, un disque USB 3 retombé en USB 2 : le système n'en
# garde aucune alerte. Les identifiants se lisent avec lsusb.
#
# Contrôles :
#   - périphérique exigé absent → CRITICAL
#   - vitesse inférieure à -v Mb/s → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un modem et une clé de licence :
#   ./check_usb_presence.sh -u 0403:6001,096e:0201
#
#   Un disque, reconnu à son numéro de série :
#   ./check_usb_presence.sh -u 174c:55aa:ABC123 -v 5000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_usb_presence]=/usr/lib/nagios/plugins/check_usb_presence.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exiges=""
vitesse=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Périphériques exigés : fabricant:produit ou fabricant:produit:numéro de
      série, séparés par des virgules (obligatoire)
  -v  Vitesse minimale exigée, en Mb/s (facultatif ; 480 = USB 2, 5000 = USB 3)
AIDE
}

while getopts "u:v:h" opt; do
    case $opt in
        u) exiges="$OPTARG" ;;
        v) vitesse="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$vitesse" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour vitesse : ${vitesse}"; exit $UNKNOWN; }

prefixe="Périphériques USB"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a etats=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${etats[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

[[ -n "$exiges" ]] || { echo "UNKNOWN - ${prefixe} : préciser les périphériques avec -u"; exit $UNKNOWN; }
racine=/sys/bus/usb/devices
[[ -d "$racine" ]] || { echo "UNKNOWN - ${prefixe} : aucun bus USB sur cette machine"; exit $UNKNOWN; }
total=0; presents=0; noms=""
while IFS=: read -r fabricant produit serie; do
    [[ -z "$fabricant" ]] && continue
    [[ "$fabricant" =~ ^[0-9a-fA-F]{4}$ && "$produit" =~ ^[0-9a-fA-F]{4}$ ]] || { echo "UNKNOWN - ${prefixe} : identifiant invalide (${fabricant}:${produit})"; exit $UNKNOWN; }
    total=$((total + 1)); trouve=""
    for d in "${racine}"/*; do
        [[ "$(cat "${d}/idVendor" 2>/dev/null)" == "${fabricant,,}" && "$(cat "${d}/idProduct" 2>/dev/null)" == "${produit,,}" ]] || continue
        [[ -z "$serie" || "$(cat "${d}/serial" 2>/dev/null)" == "$serie" ]] && { trouve=$d; break; }
    done
    if [[ -z "$trouve" ]]; then signaler $CRITICAL "${fabricant}:${produit}${serie:+ (${serie})} absent"; continue; fi
    presents=$((presents + 1)); nom=$(cat "${trouve}/product" 2>/dev/null | sed 's/ *$//'); nom=${nom:-${fabricant}:${produit}}; noms+="${noms:+, }${nom}"
    rythme=$(cat "${trouve}/speed" 2>/dev/null)
    [[ -n "$vitesse" ]] && LC_ALL=C awk -v a="${rythme:-0}" -v b="$vitesse" 'BEGIN { exit !(a < b) }' && signaler $WARNING "${nom} branché à ${rythme} Mb/s au lieu de ${vitesse}"
done < <(tr ',' '\n' <<< "$exiges")
mesure presents "$presents" "" "" "${total}:"
mesure exiges "$total"
conclure "${presents} périphérique(s) présent(s) : ${noms}"
