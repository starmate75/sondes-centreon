#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_statut_betterstack.sh
# Description : Lit la page d'état publique d'un fournisseur hébergée par
#               Better Stack (Better Uptime) : ressources en panne et
#               disponibilité affichée
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_statut_betterstack.sh <page> [-x <valeur>]
#               [-c <valeur>] [-d <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La page publie aussi la disponibilité mesurée de chaque ressource : de quoi
# comparer à l'engagement de service du fournisseur.
#
# Contrôles :
#   - ressource arrêtée (downtime) → CRITICAL ; dégradée → WARNING ; en
#     maintenance : ignorée
#   - disponibilité affichée sous -d % (facultatif) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_statut_betterstack.sh status.betterstack.com
#
#   Engagement de 99,9 % :
#   ./check_statut_betterstack.sh status.exemple.com -d 99.9
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_statut_betterstack.sh $ARG1$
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
composants=""
disponibilite=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <page> [options]

  <page>  Page d'état hébergée par Better Stack, par exemple status.exemple.com
        (premier argument)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -c  Expression régulière des ressources suivies (défaut : toutes)
  -d  Disponibilité affichée d'une ressource sous laquelle alerter, en %
      (facultatif)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "x:c:d:t:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        c) composants="$OPTARG" ;;
        d) disponibilite="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Page d'état hébergée par Better Stack : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<page> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in disponibilite delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="État ${hote}"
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

page=${hote#http*://}
base_url="https://${page%%/*}"
[[ "$hote" == http://* ]] && base_url="http://${page%%/*}"
appel_json /index.json reponse
jq -e '.data.type == "status_page"' <<< "$reponse" >/dev/null || { echo "UNKNOWN - ${prefixe} : ce n'est pas une page Better Stack"; exit $UNKNOWN; }
prefixe="État $(jq -r '.data.attributes.company_name // "?"' <<< "$reponse")"
total=0; en_defaut=0; minimum=100
while IFS="$SEP" read -r nom statut part; do
    [[ -z "$nom" ]] && continue
    [[ -n "$composants" && ! "$nom" =~ $composants ]] && continue
    total=$((total + 1))
    case $statut in
        operational|maintenance|not_monitored) ;;
        downtime) en_defaut=$((en_defaut + 1)); signaler $CRITICAL "${nom} en panne" ;;
        *) en_defaut=$((en_defaut + 1)); signaler $WARNING "${nom} : ${statut}" ;;
    esac
    [[ -z "$part" ]] && continue
    LC_ALL=C awk -v a="$part" -v b="$minimum" 'BEGIN { exit !(a < b) }' && minimum=$part
    [[ -n "$disponibilite" ]] && LC_ALL=C awk -v a="$part" -v b="$disponibilite" 'BEGIN { exit !(a < b) }' && signaler $WARNING "${nom} : disponibilité affichée de ${part} % (attendu ${disponibilite} %)"
done < <(jq -r '.included[] | select(.type == "status_page_resource") | .attributes | [.public_name, .status, (if .availability then (.availability * 100000 | floor / 1000) else "" end)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune ressource${composants:+ ne correspond à ${composants}}"; exit $UNKNOWN; }
mesure ressources "$total"
mesure ressources_en_defaut "$en_defaut" "" 1
perfdata+="'disponibilite_minimale'=${minimum}%;${disponibilite:+${disponibilite}:};;0;100 "
conclure "${total} ressource(s) en service, disponibilité minimale affichée ${minimum} %"
