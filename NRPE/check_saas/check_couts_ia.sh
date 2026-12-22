#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_couts_ia.sh
# Description : Suit la dépense du mois sur les API d'intelligence artificielle
#               d'OpenAI ou d'Anthropic, et la projette à la fin du mois
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_couts_ia.sh <fournisseur> [-x <valeur>] [-u <valeur>]
#               [-w <n>] [-c <n>] [-P] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une boucle dans un agent ou une clé volée dépense en une nuit le budget du
# trimestre. Les deux fournisseurs demandent une clé d'administration,
# distincte des clés d'appel.
#
# Les montants arrivent avec quelques heures de retard, jusqu'à vingt-quatre.
# L'API d'Anthropic utilisée ici est en version bêta. Le mois est compté en
# temps universel.
#
# Contrôles :
#   - dépense depuis le 1er du mois ≥ -w / -c dollars (facultatif)
#   - avec -P, dépense projetée en fin de mois ≥ -w → WARNING, à partir du
#     troisième jour
#
# Fichier d'identifiants (-C, défaut /etc/centreon/couts_ia_credentials.conf ;
# facultatif) :
# Clé d'administration OpenAI, droit api.usage.read :
#   IA_CLE_OPENAI="xxxxxxxxxxxx"
# Clé d'administration de la console Claude :
#   IA_CLE_ANTHROPIC="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_couts_ia.sh openai
#
#   Budget de 200 dollars, prévenir dès que la tendance le dépasse :
#   ./check_couts_ia.sh anthropic -w 200 -c 250 -P
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_couts_ia.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
relais=""
url=""
budget_warning=""
budget_critical=""
projection=0
fichier_creds="/etc/centreon/couts_ia_credentials.conf"
delai=20
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <fournisseur> [options]

  <fournisseur>  Fournisseur : openai ou anthropic (premier argument)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse de l'API, pour un relais interne (défaut : celle du fournisseur)
  -w  Dépense du mois avant WARNING, en dollars (facultatif)
  -c  Dépense du mois avant CRITICAL, en dollars (facultatif)
  -P  Appliquer -w à la dépense projetée en fin de mois
  -C  Fichier d'identifiants (défaut /etc/centreon/couts_ia_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "x:u:w:c:PC:t:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        w) budget_warning="$OPTARG" ;;
        c) budget_critical="$OPTARG" ;;
        P) projection=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Fournisseur : openai ou anthropic : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<fournisseur> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in budget_warning budget_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

prefixe="Coût IA ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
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

debut_mois=$(date -u +%Y-%m-01)
case $hote in
    openai) cle=${IA_CLE_OPENAI:-}; base_url=${url:-https://api.openai.com}; prefixe="Coût OpenAI" ;;
    anthropic) cle=${IA_CLE_ANTHROPIC:-}; base_url=${url:-https://api.anthropic.com}; prefixe="Coût Anthropic" ;;
    *) echo "UNKNOWN - Fournisseur inconnu : ${hote} (openai ou anthropic)"; exit $UNKNOWN ;;
esac
base_url=${base_url%/}
[[ -z "$cle" ]] && { echo "UNKNOWN - ${prefixe} : clé absente de ${fichier_creds}"; exit $UNKNOWN; }
if [[ "$hote" == "openai" ]]; then
    entete_curl "Authorization: Bearer ${cle}"
    route="/v1/organization/costs?start_time=$(date -u -d "$debut_mois" +%s)&bucket_width=1d&limit=31"
    calcul='[.data[].results[].amount.value | tonumber] | add // 0'
else
    entete_curl "x-api-key: ${cle}"
    entete_curl "anthropic-version: 2023-06-01"
    entete_curl "anthropic-beta: analytics-usage-cost-2026-08-24"
    route="/v1/organizations/analytics/cost?starting_at=${debut_mois}T00:00:00Z"
    # Montants en cents
    calcul='[.data[].cost.amount | tonumber] | add // 0 | . / 100'
fi
depense=0; suite=""
while :; do
    appel_json "${route}${suite:+&page=${suite}}" reponse
    jq -e '.data | type == "array"' <<< "$reponse" >/dev/null || lecture_ratee
    depense=$(LC_ALL=C awk -v a="$depense" -v b="$(jq -r "$calcul" <<< "$reponse")" 'BEGIN { printf "%.4f", a + b }')
    [[ "$(jq -r '.has_more // false' <<< "$reponse")" == "true" ]] || break
    suite=$(jq -r '.next_page | @uri' <<< "$reponse")
done
ecoule=$(($(date +%s) - $(date -u -d "$debut_mois" +%s)))
duree_mois=$(($(date -u -d "${debut_mois} +1 month" +%s) - $(date -u -d "$debut_mois" +%s)))
depense=$(LC_ALL=C awk -v d="$depense" 'BEGIN { printf "%.2f", d }')
projete=$(LC_ALL=C awk -v d="$depense" -v e="$ecoule" -v m="$duree_mois" 'BEGIN { printf "%.2f", d * m / (e > 0 ? e : 1) }')
comparer "$depense" "$budget_warning" "$budget_critical" "${depense} \$ dépensés ce mois-ci"
if (( projection == 1 && ecoule > 172800 && etat == OK )); then comparer "$projete" "$budget_warning" "" "dépense projetée de ${projete} \$ en fin de mois, ${depense} \$ à ce jour"; fi
mesure depense_du_mois "$depense" "" "$budget_warning" "$budget_critical"
mesure depense_projetee "$projete"
conclure "${depense} \$ dépensés ce mois-ci, ${projete} \$ projetés en fin de mois"
