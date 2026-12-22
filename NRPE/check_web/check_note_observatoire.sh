#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_note_observatoire.sh
# Description : Suit la note de sécurité d'un site web selon l'Observatoire
#               HTTP de Mozilla (CSP, cookies, HSTS, intégrité des scripts…)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_note_observatoire.sh <site> [-u <valeur>] [-x <valeur>]
#               [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La note chute sans bruit quand une mise à jour du serveur ou du CMS fait
# disparaître un en-tête. Le site est analysé par Mozilla, donc vu de
# l'extérieur ; pour un site interne, utiliser check_entetes_http.sh.
#
# Une analyse de moins d'une minute est réutilisée par le service. Un contrôle
# par jour suffit.
#
# Contrôles :
#   - score < -w / -c (défaut 70 / 40, sur une échelle qui dépasse 100)
#   - site injoignable par Mozilla → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_note_observatoire.sh developer.mozilla.org
#
#   Exiger au moins A :
#   ./check_note_observatoire.sh www.exemple.com -w 90 -c 70
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_note_observatoire.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://observatory-api.mdn.mozilla.net"
relais=""
note_warning=70
note_critical=40
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du site, sans https:// (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://observatory-api.mdn.mozilla.net)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Score sous lequel passer en WARNING (défaut 70, soit B)
  -c  Score sous lequel passer en CRITICAL (défaut 40, soit D+)
  -t  Délai maximum par requête en secondes (défaut 30)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:w:c:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) note_warning="$OPTARG" ;;
        c) note_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Nom du site : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<site> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in note_warning note_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Observatoire Mozilla ${hote}"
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

[[ "$hote" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "UNKNOWN - Nom de site invalide : ${hote}"; exit $UNKNOWN; }
appel_json "/api/v2/scan?host=${hote}" reponse "400 422 500" -X POST
IFS="$SEP" read -r note score rates total erreur < <(jq -r '[(.grade // ""), (.score // ""), (.tests_failed // 0), (.tests_quantity // 0), ((.error // .message // "") | tostring | .[0:140])] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ -z "$score" ]] && { echo "UNKNOWN - ${prefixe} : analyse impossible (${erreur:-sans motif})"; exit $UNKNOWN; }
if LC_ALL=C awk -v s="$score" -v c="$note_critical" 'BEGIN { exit !(s < c) }'; then signaler $CRITICAL "note ${note} (${score}), ${rates} contrôle(s) raté(s) sur ${total} (seuil ${note_critical})"
elif LC_ALL=C awk -v s="$score" -v w="$note_warning" 'BEGIN { exit !(s < w) }'; then signaler $WARNING "note ${note} (${score}), ${rates} contrôle(s) raté(s) sur ${total} (seuil ${note_warning})"; fi
perfdata+="'score'=${score};${note_warning}:;${note_critical}:;0 "
mesure controles_rates "$rates"
conclure "note ${note}, score ${score}, ${rates} contrôle(s) raté(s) sur ${total}"
