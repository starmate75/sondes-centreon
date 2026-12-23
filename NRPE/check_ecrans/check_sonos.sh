#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sonos.sh
# Description : Surveille une installation Sonos depuis une seule enceinte :
#               enceintes disparues, versions divergentes et batteries
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_sonos.sh <ip> [-p <n>] [-S] [-k] [-n <n>] [-b <n>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Chaque enceinte Sonos connaît toutes les autres : une seule adresse suffit
# pour voir celle qui a perdu le WiFi, que l'application se contente de ne plus
# afficher.
#
# Contrôles :
#   - Enceinte interrogée injoignable → CRITICAL
#   - Enceinte disparue du groupe, avec le motif donné par Sonos → CRITICAL, ou
#     WARNING si elle est seulement éteinte ou en veille
#   - Moins d'enceintes que -n → CRITICAL
#   - Versions différentes d'une enceinte à l'autre → WARNING : mise à jour
#     inachevée
#   - Batterie d'une enceinte portable hors de son socle
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_sonos.sh 192.0.2.10
#
#   Cinq enceintes, la portable ignorée :
#   ./check_sonos.sh 192.0.2.10 -n 5 -E '^Terrasse$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_sonos.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=1400
https=0
insecure=0
attendues=""
batterie=20
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Sonos (premier argument)
  -p  Port (défaut 1400)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Enceintes attendues, CRITICAL s'il en manque (défaut : aucun contrôle)
  -b  Batterie d'une enceinte portable en %, WARNING en dessous (défaut 20)
  -E  Expression régulière des pièces à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:b:E:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) attendues="$OPTARG" ;;
        b) batterie="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port attendues batterie delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Sonos ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

appel /ZoneGroupTopology/Control reponse "" -H 'Content-Type: text/xml; charset="utf-8"' -H 'SOAPACTION: "urn:schemas-upnp-org:service:ZoneGroupTopology:1#GetZoneGroupState"' \
    --data '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:GetZoneGroupState xmlns:u="urn:schemas-upnp-org:service:ZoneGroupTopology:1"/></s:Body></s:Envelope>'
# La topologie est un document XML échappé dans la réponse
topologie=$(tr -d '\r\n' <<< "$reponse" | sed 's/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g; s/&amp;/\&/g; s/&apos;/'"'"'/g; s/>/>\n/g')
[[ "$topologie" == *"<ZoneGroupMember "* ]] || lecture_ratee
attribut() { sed -nE "s/.* $2=\"([^\"]*)\".*/\1/p" <<< "$1" | head -1; }
total=0; versions=","; groupes=$(grep -c '<ZoneGroup ' <<< "$topologie")
while IFS= read -r ligne; do
    piece=$(attribut "$ligne" ZoneName)
    # Les enceintes appairées et caissons sont présents, mais masqués dans l'application
    [[ -n "$exclusion" && "$piece" =~ $exclusion ]] && continue
    total=$((total + 1))
    version=$(attribut "$ligne" SoftwareVersion)
    [[ -n "$version" && "$versions" != *",${version},"* ]] && versions+="${version},"
    details=$(attribut "$ligne" MoreInfo)
    if [[ "$details" =~ (^|,)BattPct:([0-9]+) ]]; then
        niveau=${BASH_REMATCH[2]}
        [[ "$details" == *"BattChg:CHARGING"* ]] || comparer_bas "$niveau" "$batterie" "" "${piece} : batterie à ${niveau} %"
        mesure "batterie_${piece}" "$niveau" % "$batterie"
    fi
done < <(grep -E '<(ZoneGroupMember|Satellite) ' <<< "$topologie")
disparues=0
while IFS= read -r ligne; do
    [[ -z "$ligne" ]] && continue
    piece=$(attribut "$ligne" ZoneName); motif=$(attribut "$ligne" Reason)
    [[ -n "$exclusion" && "$piece" =~ $exclusion ]] && continue
    disparues=$((disparues + 1))
    case ${motif,,} in
        *power*|*sleep*) signaler $WARNING "${piece} éteinte ou en veille" ;;
        *) signaler $CRITICAL "${piece} disparue${motif:+ (${motif})}" ;;
    esac
done < <(sed -n '/<VanishedDevices>/,/<\/VanishedDevices>/p' <<< "$topologie" | grep '<Device ')
[[ -n "$attendues" ]] && (( total < ${attendues%.*} )) && signaler $CRITICAL "${total} enceinte(s) présente(s) sur ${attendues} attendues"
versions=${versions#,}; versions=${versions%,}
[[ "$versions" == *,* ]] && signaler $WARNING "versions différentes : ${versions//,/, }"
mesure enceintes "$total"
mesure enceintes_disparues "$disparues"
conclure "${total} enceinte(s) en ${groupes} groupe(s), version ${versions:-?}"
