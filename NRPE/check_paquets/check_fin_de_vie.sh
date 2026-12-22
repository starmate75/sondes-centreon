#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_fin_de_vie.sh
# Description : Prévient avant la fin de support d'un logiciel ou d'un système
#               (Debian, PHP, PostgreSQL, Kubernetes, Windows Server, matériel
#               réseau…), d'après endoflife.date
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_fin_de_vie.sh <produit> [-u <valeur>] [-x <valeur>]
#               [-v <valeur>] [-i <valeur>] [-w <n>] [-c <n>] [-e] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La liste des produits et de leurs branches est sur https://endoflife.date.
# Après la fin de support, plus aucune faille n'est corrigée : une migration se
# prépare des mois à l'avance.
#
# Un contrôle par jour suffit.
#
# Contrôles :
#   - support terminé, ou terminant dans moins de -c jours (défaut 30) →
#     CRITICAL ; dans moins de -w jours (défaut 180) → WARNING
#   - avec -e, la date du support étendu remplace celle du support normal
#   - avec -i, version installée plus ancienne que le dernier correctif de la
#     branche → WARNING
#   - produit ou branche inconnus → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_fin_de_vie.sh debian -v 12
#
#   PHP 8.3, avec contrôle du correctif installé :
#   ./check_fin_de_vie.sh php -v 8.3 -i 8.3.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_fin_de_vie.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://endoflife.date"
relais=""
version=""
installee=""
jours_warning=180
jours_critical=30
etendu=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <produit> [options]

  <produit>  Produit au sens d'endoflife.date, par exemple debian, php,
        postgresql (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://endoflife.date)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -v  Branche utilisée, par exemple 12, 8.3 ou 2022 (obligatoire)
  -i  Version exacte installée, pour signaler les correctifs en retard
      (facultatif)
  -w  Jours avant la fin de support pour WARNING (défaut 180)
  -c  Jours avant la fin de support pour CRITICAL (défaut 30)
  -e  Tenir compte du support étendu (LTS, ESM…) quand il existe
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:v:i:w:c:et:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        v) version="$OPTARG" ;;
        i) installee="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        e) etendu=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Produit au sens d'endoflife.date : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<produit> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours_warning jours_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Fin de vie ${hote}"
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

[[ "$hote" =~ ^[a-z0-9.+_-]+$ ]] || { echo "UNKNOWN - Produit invalide : ${hote}"; exit $UNKNOWN; }
[[ "$version" =~ ^[A-Za-z0-9.+_-]+$ ]] || { echo "UNKNOWN - Branche manquante ou invalide (-v)"; exit $UNKNOWN; }
appel "/api/v1/products/${hote}/releases/${version}" reponse 404
[[ "$code_http" == "404" ]] && { echo "UNKNOWN - ${prefixe} : produit ou branche ${version} inconnus d'endoflife.date"; exit $UNKNOWN; }
jq -e '.result.name' <<< "$reponse" >/dev/null 2>&1 || lecture_ratee
IFS="$SEP" read -r termine fin fin_etendue derniere date_derniere < <(jq -r '.result | [(.isEol // false), (.eolFrom // ""), (.eoesFrom // ""), (.latest.name // ""), (.latest.date // "")] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
prefixe="Fin de vie ${hote} ${version}"
echeance=$fin; genre="support"
if (( etendu == 1 )) && [[ -n "$fin_etendue" ]]; then echeance=$fin_etendue; genre="support étendu"; termine="false"; fi
if [[ -n "$echeance" ]]; then
    reste=$((($(date -d "$echeance" +%s) - $(date -d "$(date +%F)" +%s)) / 86400))
    jour=$(date -d "$echeance" +%d/%m/%Y)
    if (( reste < 0 )); then signaler $CRITICAL "${genre} terminé depuis le ${jour}$([[ -n "$fin_etendue" && "$etendu" == "0" ]] && echo " (support étendu jusqu'au $(date -d "$fin_etendue" +%d/%m/%Y))")"
    elif (( reste < jours_critical )); then signaler $CRITICAL "${genre} terminé le ${jour}, dans ${reste} j"
    elif (( reste < jours_warning )); then signaler $WARNING "${genre} terminé le ${jour}, dans ${reste} j"; fi
    perfdata+="'jours_restants'=${reste};${jours_warning}:;${jours_critical}: "
    detail="${genre} jusqu'au ${jour}, encore ${reste} j"
elif [[ "$termine" == "true" ]]; then signaler $CRITICAL "support terminé, date non publiée"; detail=""
else detail="maintenu, aucune fin de support annoncée"; fi
if [[ -n "$installee" && -n "$derniere" && "$installee" != "$derniere" && "$(printf '%s\n%s\n' "$installee" "$derniere" | sort -V | tail -1)" == "$derniere" ]]; then
    signaler $WARNING "version ${installee} installée, ${derniere} disponible depuis le $(date -d "${date_derniere:-today}" +%d/%m/%Y)"
fi
conclure "${detail}${derniere:+, dernier correctif ${derniere}}"
