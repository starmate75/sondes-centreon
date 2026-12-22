#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_statut_aws.sh
# Description : Surveille les incidents publics d'Amazon Web Services, filtrés
#               sur les régions et les services utilisés, sans compte AWS
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_statut_aws.sh [-u <valeur>] [-x <valeur>] [-r <valeur>]
#               [-s <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La page de santé publique d'AWS ne liste que les incidents de grande ampleur
# ; ceux qui ne touchent qu'un compte ne se lisent que dans AWS Health, avec un
# abonnement. Suivre aussi us-east-1 : IAM, Route 53 et CloudFront en dépendent
# dans toutes les régions.
#
# Contrôles :
#   - incident en cours, service interrompu (état 3) → CRITICAL ; dégradé (état
#     2) → WARNING
#   - information (état 1) : comptée
#   - les services touchés sont relus un par un quand -s est donné
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Paris, et la région dont dépendent les services mondiaux :
#   ./check_statut_aws.sh -r 'eu-west-3|us-east-1'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_statut_aws.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://health.aws.amazon.com"
relais=""
regions=""
services=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://health.aws.amazon.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -r  Expression régulière des régions suivies, par exemple
      'eu-west-3|eu-west-1' (défaut : toutes)
  -s  Expression régulière des services suivis (défaut : tous)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:r:s:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        r) regions="$OPTARG" ;;
        s) services="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="État AWS"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

fichier=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$fichier"' EXIT
# Réponse en UTF-16 : elle contient des octets nuls qu'une variable ne peut pas garder
appel /public/currentevents ignore "" -o "$fichier"
evenements=$(iconv -f UTF-16 -t UTF-8 "$fichier" 2>/dev/null)
jq -e 'type == "array"' <<< "$evenements" >/dev/null 2>&1 || evenements=$(cat "$fichier")
jq -e 'type == "array"' <<< "$evenements" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : réponse illisible"; exit $UNKNOWN; }
total=0; suivis=0
while IFS="$SEP" read -r region titre gravite depuis touches exemples; do
    [[ -z "$region" ]] && continue
    total=$((total + 1))
    [[ -n "$regions" && ! "$region" =~ $regions ]] && continue
    [[ -n "$services" && "$touches" == "0" ]] && continue
    suivis=$((suivis + 1))
    texte="${region} : ${titre}, depuis $(duree "$depuis")${exemples:+ (${touches} service(s) : ${exemples})}"
    case $gravite in
        3) signaler $CRITICAL "$texte" ;;
        2) signaler $WARNING "$texte" ;;
    esac
done < <(jq -r --arg services "$services" '.[] | . as $e
    | ((.arn // "") | split(":")[3] // "") as $r
    | [(.impacted_services // {})[] | {nom: .service_name, etat: (.current | tonumber? // 0)} | select($services == "" or (.nom | test($services; "i")))] as $t
    | [(if $r == "" or $r == "global" then "mondial" else $r end), (.summary // .service_name), (if $services == "" or ($t | length) == 0 then (.status | tonumber? // 1) else ([$t[].etat] | max) end), (now - (.date | tonumber) | floor), ($t | length), ([$t[] | select(.etat > 0) | .nom] | .[0:3] | join(", "))]
    | map(tostring) | join("\u001f")' <<< "$evenements")
wait $! || lecture_ratee
mesure incidents_aws "$total"
mesure incidents_suivis "$suivis" "" 1
conclure "aucun incident sur le périmètre suivi (${total} en cours chez AWS)"
