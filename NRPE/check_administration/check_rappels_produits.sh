#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rappels_produits.sh
# Description : Signale les rappels de produits publiés par RappelConso qui
#               correspondent à une marque, un type de produit ou un
#               code-barres
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rappels_produits.sh <recherche> [-u <valeur>]
#               [-x <valeur>] [-j <n>] [-c <valeur>] [-E <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une dizaine de rappels paraissent chaque jour en France : batteries qui
# prennent feu, aliments contaminés, jouets dangereux. Personne ne lit la liste
# ; la sonde ne remonte que ce qu'on possède ou ce qu'on vend.
#
# Contrôles :
#   - rappel publié depuis moins de -j jours (défaut 14) → WARNING, avec le
#     motif
#   - risque d'incendie, de choc électrique ou de brûlure → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rappels_produits.sh "lave-vaisselle"
#
#   Batteries et chargeurs :
#   ./check_rappels_produits.sh batterie -c 'électriques|bricolage' -j 30
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rappels_produits.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://data.economie.gouv.fr"
relais=""
jours=14
categorie=""
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <recherche> [options]

  <recherche>  Mot, marque ou code-barres recherché (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://data.economie.gouv.fr)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -j  Ancienneté maximale du rappel, en jours (défaut 14)
  -c  Expression régulière sur la catégorie, par exemple
      'électriques|alimentation'
  -E  Expression régulière des rappels à ignorer (produit ou marque)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:j:c:E:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        c) categorie="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Mot : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<recherche> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Rappel de produits ${hote}"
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
appel_json /api/explore/v2.1/catalog/datasets/rappelconso-v2-gtin-espaces/records reponse "" -G --data-urlencode "limit=100" --data-urlencode "order_by=date_publication desc" --data-urlencode "where=search(\"${texte}\") and date_publication >= date'$(date -d "-${jours%.*} days" +%F)'"
trouves=0
while IFS="$SEP" read -r jour marque libelle motif risque famille fiche; do
    [[ -z "$jour" ]] && continue
    [[ -n "$categorie" ]] && ! grep -qiE -- "$categorie" <<< "$famille" && continue
    [[ -n "$exclusion" ]] && grep -qiE -- "$exclusion" <<< "${marque} ${libelle}" && continue
    trouves=$((trouves + 1)); gravite=$WARNING
    grep -qiE 'incendie|choc [ée]lectrique|br[ûu]lure|explosion' <<< "${risque} ${motif}" && gravite=$CRITICAL
    signaler $gravite "${marque} ${libelle} : ${motif} (${fiche})"
done < <(jq -r '.results | unique_by(.numero_fiche) | sort_by(.date_publication) | reverse[] | [.date_publication, (.marque_produit // ""), ((.libelle // .modeles_ou_references // "") | .[0:70]), ((.motif_rappel // "motif non précisé") | .[0:110]), (.risques_encourus // ""), (.categorie_produit // "" | . + " "), (.lien_vers_la_fiche_rappel // "")] | map(gsub("[\n\t]+"; " ")) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
mesure rappels "$trouves" "" 1
conclure "aucun rappel correspondant en ${jours} j"
