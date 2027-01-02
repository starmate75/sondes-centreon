#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_marches_publics.sh
# Description : Signale les nouveaux appels d'offres publics (BOAMP) qui
#               correspondent à un métier et à un territoire, avec leur date
#               limite
# Version     : 1.1
# Modif       : 1.1 : apostrophes échappées dans le filtre jq
# Usage       : ./check_marches_publics.sh <recherche> [-u <valeur>]
#               [-x <valeur>] [-j <n>] [-d <valeur>] [-E <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les délais de réponse descendent à deux semaines : un avis découvert dix
# jours après sa parution est souvent perdu. La recherche porte sur les mots
# entiers de l'objet, accents indifférents.
#
# Contrôles :
#   - avis de marché paru depuis moins de -j jours (défaut 2) → WARNING, avec
#     l'acheteur et la date limite
#   - date limite déjà passée : ignoré
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_marches_publics.sh supervision
#
#   Infogérance en Bretagne :
#   ./check_marches_publics.sh infogérance -d 22,29,35,56 -j 7
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_marches_publics.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://boamp-datadila.opendatasoft.com"
relais=""
jours=2
departements=""
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <recherche> [options]

  <recherche>  Mots cherchés dans l'objet des marchés (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://boamp-datadila.opendatasoft.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -j  Ancienneté maximale de la parution, en jours (défaut 2)
  -d  Départements, séparés par des virgules, par exemple 29,56 (défaut : toute
      la France)
  -E  Expression régulière des objets à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:j:d:E:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        d) departements="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Mots cherchés dans l'objet des marchés : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<recherche> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Marchés publics ${hote}"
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

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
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

texte=$(tr -d '"\\' <<< "$hote")
[[ "$departements" =~ ^[0-9AB,\ ]*$ ]] || { echo "UNKNOWN - Départements invalides : ${departements}"; exit $UNKNOWN; }
condition="nature=\"APPEL_OFFRE\" and dateparution >= date'$(date -d "-${jours%.*} days" +%F)' and search(objet, \"${texte}\")"
if [[ -n "$departements" ]]; then d=${departements// /}; condition+=" and code_departement in (\"${d//,/\",\"}\")"; fi
appel_json /api/explore/v2.1/catalog/datasets/boamp/records reponse "" -G --data-urlencode "limit=100" --data-urlencode "order_by=dateparution desc" --data-urlencode "where=${condition}"
trouves=0
while IFS="$SEP" read -r objet acheteur limite numero; do
    [[ -z "$numero" ]] && continue
    [[ -n "$exclusion" ]] && grep -qiE -- "$exclusion" <<< "$objet" && continue
    [[ -n "$limite" && $(date -d "$limite" +%s) -lt $(date +%s) ]] && continue
    trouves=$((trouves + 1))
    signaler $WARNING "${objet} (${acheteur}${limite:+, réponse avant le $(date -d "$limite" +%d/%m/%Y)}, avis ${numero})"
done < <(jq -r '.results[] | [(.objet // "sans objet"), (.nomacheteur // "?"), (.datelimitereponse // ""), .idweb] | map(gsub("&#0?39;"; "\u2019") | gsub("&amp;"; "&") | gsub("[\n\t ]+"; " ")) | [(.[0] | .[0:120]), (.[1] | .[0:60]), .[2], .[3]] | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
mesure avis "$trouves" "" 1
conclure "aucun nouvel appel d'offres en ${jours} j"
