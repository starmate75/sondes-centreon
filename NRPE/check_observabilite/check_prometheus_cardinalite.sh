#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prometheus_cardinalite.sh
# Description : Surveille le nombre de séries actives d'un serveur Prometheus
#               et sa progression, et nomme les métriques qui en créent le plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_prometheus_cardinalite.sh <ip> [-p <n>] [-S] [-k]
#               [-w <n>] [-c <n>] [-g <n>] [-f <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La mémoire de Prometheus dépend du nombre de séries, pas du nombre de
# machines. Une étiquette qui prend une valeur par requête ou par utilisateur
# le fait exploser en quelques heures, et le serveur meurt faute de mémoire. La
# sonde donne le coupable avec l'alerte.
#
# Contrôles :
#   - séries actives ≥ -w / -c (défaut 1000000 / 3000000)
#   - hausse ≥ -g % par rapport au plus ancien relevé de la fenêtre (défaut 30
#     % en un jour) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_prometheus_cardinalite.sh 192.0.2.10
#
#   Petit serveur :
#   ./check_prometheus_cardinalite.sh 192.0.2.10 -w 200000 -c 400000
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_prometheus_cardinalite.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9090
https=0
insecure=0
seuil_warning=1000000
seuil_critical=3000000
hausse_warning=30
fenetre=1440
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Prometheus cardinalité (premier argument)
  -p  Port (défaut 9090)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Séries actives avant WARNING (défaut 1000000)
  -c  Séries actives avant CRITICAL (défaut 3000000)
  -g  Hausse du nombre de séries sur la fenêtre avant WARNING, en % (défaut 30)
  -f  Fenêtre de comparaison, en minutes (défaut 1440, soit un jour)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:g:f:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        g) hausse_warning="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical hausse_warning fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Prometheus cardinalité ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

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

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

appel_json "/api/v1/status/tsdb?limit=3" reponse
series=$(jq -r '.data.headStats.numSeries // empty' <<< "$reponse")
[[ -z "$series" ]] && { echo "UNKNOWN - ${prefixe} : nombre de séries absent de la réponse"; exit $UNKNOWN; }
principales=$(jq -r '[.data.seriesCountByMetricName[]? | "\(.name) \(.value)"] | join(", ")' <<< "$reponse")
etiquette=$(jq -r '[.data.labelValueCountByLabelName[]? | "\(.name) \(.value)"][0] // "?"' <<< "$reponse")

fichier_etat="/var/tmp/check_prometheus_cardinalite_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
maintenant=$(date +%s)
limite=$((maintenant - ${fenetre%.*} * 60))
ancien=$(awk -v l="$limite" '$1 >= l { print $2; exit }' "$fichier_etat" 2>/dev/null)
provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans /var/tmp"; exit $UNKNOWN; }
{ awk -v l="$limite" '$1 >= l' "$fichier_etat" 2>/dev/null; echo "${maintenant} ${series}"; } > "$provisoire"
mv -f "$provisoire" "$fichier_etat"

progression=0
[[ -n "$ancien" ]] && progression=$(LC_ALL=C awk -v a="$ancien" -v s="$series" 'BEGIN { printf "%.0f", (a > 0) ? (s - a) * 100 / a : 0 }')
comparer "$series" "$seuil_warning" "$seuil_critical" "${series} séries actives, surtout ${principales}"
comparer "$progression" "$hausse_warning" "" "séries en hausse de ${progression} % (${ancien} → ${series}), surtout ${principales}"
mesure series "$series" "" "$seuil_warning" "$seuil_critical"
conclure "${series} séries actives (${progression} % sur la fenêtre), surtout ${principales} / étiquette la plus variée : ${etiquette} valeurs"
