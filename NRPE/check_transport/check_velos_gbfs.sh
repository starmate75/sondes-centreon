#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_velos_gbfs.sh
# Description : Vérifie qu'il reste des vélos, ou des places, à une station de
#               vélos partagés, sur tout réseau au format ouvert GBFS (Vélib',
#               Vélo'v, V3…)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_velos_gbfs.sh <flux> [-x <valeur>] [-s <valeur>]
#               [-v <n>] [-p <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le format GBFS est imposé en France à tous les réseaux : leurs adresses sont
# sur transport.data.gouv.fr. Les versions 2 et 3 du format sont lues.
#
# Contrôles :
#   - vélos disponibles < -v (défaut 3) → WARNING ; aucun → CRITICAL
#   - places libres < -p (facultatif) → WARNING ; aucune → CRITICAL
#   - station fermée → CRITICAL ; muette depuis plus d'un jour → UNKNOWN
#   - plusieurs stations correspondantes : leurs vélos et leurs places sont
#     additionnés
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_velos_gbfs.sh https://velib-metropole-opendata.smovengo.cloud/opendata/Velib_Metropole/gbfs.json -s 'Benjamin Godard'
#
#   Deux stations voisines, départ et arrivée :
#   ./check_velos_gbfs.sh https://exemple.fr/gbfs.json -s '^Gare (Nord|Sud)' -v 2 -p 2
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_velos_gbfs.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
relais=""
station=""
velos=3
places=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <flux> [options]

  <flux>  Adresse du fichier gbfs.json du réseau (premier argument)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -s  Identifiant de la station, ou expression régulière sur son nom
      (obligatoire)
  -v  Vélos disponibles sous lesquels passer en WARNING (défaut 3)
  -p  Places libres sous lesquelles passer en WARNING (facultatif)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "x:s:v:p:t:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        s) station="$OPTARG" ;;
        v) velos="$OPTARG" ;;
        p) places="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse du fichier gbfs.json du réseau : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<flux> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in velos places delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Vélos partagés ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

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
        echo "UNKNOWN - ${prefixe} : source injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    # Une page d'erreur HTML n'apprend rien : seul son titre est gardé
    if [[ "$contenu_appel" == *"<html"* ]]; then contenu_appel=$(tr '\n' ' ' <<< "$contenu_appel" | sed -n 's:.*<title>\([^<]*\)</title>.*:\1:p'); fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), quota de la source épuisé ou accès fermé"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, argument ou droits à vérifier"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $UNKNOWN ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

[[ -z "$station" ]] && { echo "UNKNOWN - Station manquante (-s)"; exit $UNKNOWN; }
[[ "$hote" =~ ^https?:// ]] || { echo "UNKNOWN - Adresse attendue : ${hote}"; exit $UNKNOWN; }
prefixe="Vélos partagés"; base_url=""
appel_json "$hote" index
IFS="$SEP" read -r adresse_etat adresse_noms < <(jq -r '(.data.feeds // ([.data[]? | objects | .feeds][0]) // []) as $f | [([$f[] | select(.name == "station_status") | .url][0] // ""), ([$f[] | select(.name == "station_information") | .url][0] // "")] | join("\u001f")' <<< "$index")
wait $! || lecture_ratee
[[ -z "$adresse_etat" || -z "$adresse_noms" ]] && { echo "UNKNOWN - ${prefixe} : ce réseau ne publie pas de stations"; exit $UNKNOWN; }
appel_json "$adresse_etat" etats
appel_json "$adresse_noms" fiches
IFS="$SEP" read -r nombre nom total_velos total_places ouvertes age < <(jq -rn --arg s "$station" '
    def texte: if type == "array" then (.[0].text // "") else tostring end;
    input as $e | input as $f
    | [$f.data.stations[] | select((.station_id | tostring) == $s or (.name | texte | test($s; "i")))] as $choix
    | ([$choix[].station_id | tostring]) as $ids
    | [$e.data.stations[] | select((.station_id | tostring) as $i | $ids | index($i))] as $m
    | [($m | length), ([$choix[].name | texte] | .[0:3] | join(", ")), ([$m[] | .num_bikes_available // .num_vehicles_available // 0] | add // 0), ([$m[] | .num_docks_available // 0] | add // 0),
       ([$m[] | select((.is_installed == 1 or .is_installed == true) and (.is_renting == 1 or .is_renting == true))] | length),
       (now - ([$m[].last_reported | if type == "string" then (sub("[.][0-9]+"; "") | sub("[+-][0-9]{2}:?[0-9]{2}$"; "Z") | fromdateiso8601) else . end] | max // 0) | floor)]
    | map(tostring) | join("\u001f")' <<< "${etats}${fiches}")
wait $! || lecture_ratee
(( nombre == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune station ne correspond à ${station}"; exit $UNKNOWN; }
prefixe="Vélos partagés ${nom}"
(( ouvertes == 0 )) && signaler $CRITICAL "station fermée"
(( age > 86400 )) && signaler $UNKNOWN "station muette depuis $(duree "$age")"
if (( ouvertes > 0 )); then
    if (( total_velos == 0 )); then signaler $CRITICAL "plus aucun vélo"
    elif (( total_velos < ${velos%.*} )); then signaler $WARNING "${total_velos} vélo(s) seulement (minimum ${velos})"; fi
    if [[ -n "$places" ]]; then
        if (( total_places == 0 )); then signaler $CRITICAL "plus aucune place"
        elif (( total_places < ${places%.*} )); then signaler $WARNING "${total_places} place(s) seulement (minimum ${places})"; fi
    fi
fi
perfdata+="'velos'=${total_velos};${velos}:;;0 'places'=${total_places};${places:+${places}:};;0 "
conclure "${total_velos} vélo(s) et ${total_places} place(s) disponibles"
