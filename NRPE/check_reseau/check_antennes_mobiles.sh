#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_antennes_mobiles.sh
# Description : Signale les antennes de téléphonie mobile en panne ou en
#               maintenance dans un secteur, d'après la liste quotidienne de
#               l'Arcep
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_antennes_mobiles.sh [-u <valeur>] [-x <valeur>]
#               [-z <valeur>] [-o <valeur>] [-M] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un lien de secours 4G ou une alarme GSM dépend d'une antenne précise : quand
# elle tombe, rien ne le dit sur place. Les quatre opérateurs publient chaque
# matin leurs sites hors service.
#
# La liste paraît une fois par jour vers 10 h : une panne survenue depuis n'y
# est pas. Le code postal n'est pas toujours renseigné, préférer le code INSEE.
#
# Contrôles :
#   - antenne hors service dans le secteur → WARNING ; -c ou plus (facultatif)
#     → CRITICAL
#   - liste vieille de plus de trois jours → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une commune, un opérateur :
#   ./check_antennes_mobiles.sh -z 29019 -o Orange
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_antennes_mobiles.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://www.data.gouv.fr"
relais=""
secteur=""
operateur=""
sans_maintenance=0
critical=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://www.data.gouv.fr)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -z  Secteurs : codes INSEE de commune, codes postaux ou départements, séparés
      par des virgules (obligatoire)
  -o  Expression régulière sur l'opérateur : Orange, SFR, Free, Bouygues
  -M  Ignorer les maintenances programmées
  -c  Antennes en panne avant CRITICAL (facultatif ; WARNING dès la première)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "u:x:z:o:Mc:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        z) secteur="$OPTARG" ;;
        o) operateur="$OPTARG" ;;
        M) sans_maintenance=1 ;;
        c) critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Antennes mobiles"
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

# Fonctions jq : date ISO en secondes, puis âge de cette date. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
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

secteur=${secteur// /}
[[ "$secteur" =~ ^[0-9AB]{2,5}(,[0-9AB]{2,5})*$ ]] || { echo "UNKNOWN - Secteur manquant ou invalide (-z)"; exit $UNKNOWN; }
appel_json /api/1/datasets/sites-indisponibles/ jeu
IFS="$SEP" read -r adresse jour age < <(jq -r "$DATES"'[.resources[] | select((.format // "") == "geojson")] | sort_by(.last_modified) | last // empty | [.latest, .title, (.last_modified | age)] | map(tostring) | join("\u001f")' <<< "$jeu")
wait $! || lecture_ratee
[[ -z "$adresse" ]] && { echo "UNKNOWN - ${prefixe} : aucune liste publiée"; exit $UNKNOWN; }
(( age > 259200 )) && signaler $UNKNOWN "dernière liste vieille de $(duree "$age")"
base_url=""
appel_json "$adresse" liste
nationales=$(jq '.features | length' <<< "$liste")
(( nationales == 0 )) && signaler $UNKNOWN "liste nationale vide, publication incomplète"
pannes=0; exemples=""
while IFS="$SEP" read -r nom commune reseaux nature debut; do
    [[ -z "$nom" ]] && continue
    [[ -n "$operateur" ]] && ! grep -qiE -- "$operateur" <<< "$nom" && continue
    (( sans_maintenance == 1 )) && [[ "$nature" == "MAINT" ]] && continue
    pannes=$((pannes + 1))
    (( pannes <= 5 )) && exemples+="${exemples:+, }${nom} à ${commune} (${reseaux}$([[ "$nature" == "MAINT" ]] && echo ", maintenance")${debut:+, depuis le ${debut}})"
done < <(jq -r --arg secteur "$secteur" '($secteur | split(",")) as $codes | .features[].properties | . as $a
    | select(any($codes[]; . as $c | (($a.code_insee // "") == $c) or (($a.code_postal // "") == $c) or (($c | length) <= 3 and (($a.departement // "") | gsub(" "; "")) == $c)))
    | [.operateur, (.commune // "?"), ([to_entries[] | select(.value == "HS" and (.key | test("^(voix|data)[0-9]g$"))) | .key | sub("data"; "données ") | sub("voix"; "voix ") | sub("g$"; "G")] | join(", ") | if . == "" then "détail non précisé" else . end), (.raison // ""), ((.debut // "")[0:10])] | join("\u001f")' <<< "$liste")
wait $! || lecture_ratee
comparer "$pannes" 1 "$critical" "${pannes} antenne(s) hors service : ${exemples}"
mesure antennes_en_panne "$pannes" "" 1 "$critical"
mesure antennes_en_panne_france "$nationales"
conclure "aucune antenne hors service dans le secteur (${nationales} en France, liste du ${jour%.*})"
