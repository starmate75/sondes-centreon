#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pagespeed.sh
# Description : Suit la note de performance Google PageSpeed d'une page et ses
#               temps d'affichage (LCP, blocage, décalage)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pagespeed.sh <adresse> [-u <valeur>] [-x <valeur>]
#               [-m <valeur>] [-w <n>] [-c <n>] [-l <n>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une image de 8 Mo déposée par un rédacteur, un script publicitaire de trop :
# la page passe de deux à dix secondes et le serveur n'y est pour rien. La note
# varie de quelques points d'une mesure à l'autre.
#
# La mesure prend de dix à quarante secondes : un ou deux contrôles par jour.
# Une page très lente peut dépasser le délai de la sonde.
#
# Contrôles :
#   - note de performance < -w / -c (défaut 70 / 40)
#   - LCP ≥ -l secondes (facultatif) → WARNING ; Google juge bon jusqu'à 2,5 s
#   - page non analysable → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pagespeed_credentials.conf)
# :
# Clé d'API Google, limitée à PageSpeed Insights API :
#   PAGESPEED_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_pagespeed.sh https://www.exemple.com/
#
#   Ordinateur, affichage en moins de 2,5 s :
#   ./check_pagespeed.sh https://www.exemple.com/ -m desktop -w 90 -l 2.5
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_pagespeed.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://www.googleapis.com"
relais=""
appareil="mobile"
note_warning=70
note_critical=40
lcp=""
fichier_creds="/etc/centreon/pagespeed_credentials.conf"
delai=48
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <adresse> [options]

  <adresse>  Adresse complète de la page (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://www.googleapis.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -m  Appareil simulé : mobile ou desktop (défaut mobile)
  -w  Note de performance avant WARNING, sur 100 (défaut 70)
  -c  Note de performance avant CRITICAL, sur 100 (défaut 40)
  -l  Affichage du plus grand élément (LCP) avant WARNING, en secondes
      (facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/pagespeed_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 48)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:m:w:c:l:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        m) appareil="$OPTARG" ;;
        w) note_warning="$OPTARG" ;;
        c) note_critical="$OPTARG" ;;
        l) lcp="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse complète de la page : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<adresse> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in note_warning note_critical lcp delai; do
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
[[ -n "${PAGESPEED_CLE:-}" ]] || { echo "UNKNOWN - PAGESPEED_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="PageSpeed ${hote}"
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

entete_curl "X-goog-api-key: ${PAGESPEED_CLE}"

[[ "$hote" =~ ^https?:// ]] || { echo "UNKNOWN - Adresse complète attendue : ${hote}"; exit $UNKNOWN; }
[[ "$appareil" == "mobile" || "$appareil" == "desktop" ]] || { echo "UNKNOWN - Appareil inconnu : ${appareil}"; exit $UNKNOWN; }
appel_json "/pagespeedonline/v5/runPagespeed?strategy=${appareil}&category=performance&url=$(jq -rn --arg u "$hote" '$u | @uri')" reponse "400 500"
[[ "$code_http" == "200" ]] || { echo "UNKNOWN - ${prefixe} : analyse impossible ($(jq -r '.error.message // "sans motif"' <<< "$reponse" | tr '|\n' '/ ' | cut -c1-150))"; exit $UNKNOWN; }
IFS="$SEP" read -r note lcp_mesure blocage decalage poids < <(jq -r '.lighthouseResult | [(.categories.performance.score * 100 | round), (.audits["largest-contentful-paint"].numericValue / 10 | round / 100), (.audits["total-blocking-time"].numericValue | round), (.audits["cumulative-layout-shift"].numericValue * 1000 | round / 1000), (.audits["total-byte-weight"].numericValue // 0)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ "$note" =~ ^[0-9]+$ ]] || lecture_ratee
if (( note < ${note_critical%.*} )); then signaler $CRITICAL "note de ${note} sur 100 (minimum ${note_critical})"
elif (( note < ${note_warning%.*} )); then signaler $WARNING "note de ${note} sur 100 (minimum ${note_warning})"; fi
[[ -n "$lcp" ]] && comparer "$lcp_mesure" "$lcp" "" "plus grand élément affiché en ${lcp_mesure} s"
perfdata+="'note'=${note};${note_warning}:;${note_critical}:;0;100 "
mesure lcp "$lcp_mesure" "s" "$lcp"
mesure blocage "$blocage" "ms"
mesure decalage "$decalage"
mesure poids "${poids%.*}" "B"
conclure "note ${note} sur 100 (${appareil}), plus grand élément en ${lcp_mesure} s, page de $(octets "${poids%.*}")"
