#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sabnzbd.sh
# Description : Surveille SABnzbd : file en pause, échecs récents, serveurs de
#               nouvelles en erreur et place disque
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_sabnzbd.sh <ip> [-p <n>] [-S] [-k] [-m <n>] [-w <n>]
#               [-g <n>] [-G <n>] [-P] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# SABnzbd se met en pause seul quand le disque se remplit ou que l'abonnement
# au serveur expire, et y reste. L'application, elle, continue d'accepter les
# demandes.
#
# Contrôles :
#   - Injoignable → CRITICAL ; clé refusée → UNKNOWN
#   - File en pause → WARNING
#   - Serveur de nouvelles en erreur → WARNING ; tous en erreur → CRITICAL
#   - Téléchargements en échec sur les -m dernières heures
#   - Quota épuisé → WARNING ; place libre la plus faible des deux répertoires
#
# Fichier d'identifiants (-C, défaut /etc/centreon/sabnzbd_credentials.conf) :
#   SABNZBD_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_sabnzbd.sh 192.0.2.10
#
#   File mise en pause le jour par planification :
#   ./check_sabnzbd.sh 192.0.2.10 -P
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_sabnzbd.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8080
https=0
insecure=0
echecs=24
echecs_warn=3
libre_warn=20
libre_crit=5
ignorer_pause=0
fichier_creds="/etc/centreon/sabnzbd_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur SABnzbd (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -m  Durée d'examen des échecs en heures (défaut 24)
  -w  Téléchargements en échec dans cette durée, WARNING (défaut 3)
  -g  Place libre en Go, WARNING en dessous (défaut 20)
  -G  Place libre en Go, CRITICAL en dessous (défaut 5)
  -P  Ne pas signaler une file en pause
  -C  Fichier d'identifiants (défaut /etc/centreon/sabnzbd_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skm:w:g:G:PC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        m) echecs="$OPTARG" ;;
        w) echecs_warn="$OPTARG" ;;
        g) libre_warn="$OPTARG" ;;
        G) libre_crit="$OPTARG" ;;
        P) ignorer_pause=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port echecs echecs_warn libre_warn libre_crit delai; do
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
[[ -n "${SABNZBD_CLE:-}" ]] || { echo "UNKNOWN - SABNZBD_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="SABnzbd ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

printf 'data-urlencode = "apikey=%s"\n' "$SABNZBD_CLE" >> "$config_curl"

# Interroge un mode de l'API ; les anciennes versions répondent 200 à une clé refusée
demander() {
    appel_json "/api?output=json&mode=$2" "$1"
    [[ "$(jq -r 'if type == "object" and .status == false then "refus" else "" end' <<< "${!1}")" == "refus" ]] && { echo "UNKNOWN - ${prefixe} : $(jq -r '.error // "demande refusée"' <<< "${!1}" | tr '|' '/' | cut -c1-100)"; exit $UNKNOWN; }
}
demander file "queue&limit=0"
IFS="$SEP" read -r version pause places libre reste_mo debit quota quota_reste < <(jq -r '.queue | if . == null then error("forme") else . end | [.version, .paused, .noofslots_total, ([.diskspace1, .diskspace2 | tonumber] | min), (.mbleft | tonumber), ((.kbpersec | tonumber) * 1024 | round), (.have_quota // false), (.left_quota // "")] | map(tostring) | join("\u001f")' <<< "$file")
wait $! || lecture_ratee
[[ "$pause" == "true" ]] && (( ignorer_pause == 0 )) && signaler $WARNING "file en pause, ${places} téléchargement(s) en attente"
[[ "$quota" == "true" && "$quota_reste" =~ ^(0|-) ]] && signaler $WARNING "quota épuisé"
comparer_bas "$libre" "$libre_warn" "$libre_crit" "place libre de ${libre} Go"
demander detail "fullstatus&skip_dashboard=1"
serveurs=0; fautifs=0
while IFS="$SEP" read -r nom erreur; do
    [[ -z "$nom" ]] && continue
    serveurs=$((serveurs + 1))
    [[ -n "$erreur" ]] && { fautifs=$((fautifs + 1)); signaler $WARNING "serveur ${nom} : ${erreur:0:90}"; }
done < <(jq -r '.status.servers[]? | select(.serveractive != false or (.servererror // "") != "") | [.servername, (.servererror // "")] | map(tostring | gsub("[\n\t]"; " ")) | join("\u001f")' <<< "$detail")
wait $! || lecture_ratee
(( serveurs > 0 && fautifs == serveurs )) && signaler $CRITICAL "aucun serveur de nouvelles utilisable"
demander historique "history&failed_only=1&limit=100"
IFS="$SEP" read -r rates noms_rates < <(jq -r --argjson s "$((${echecs%.*} * 3600))" '[.history.slots[]? | select(.status == "Failed" and (now - (.completed // 0)) <= $s)] | [(length | tostring), (.[0:3] | map(.name[0:40]) | join(", "))] | join("\u001f")' <<< "$historique")
wait $! || lecture_ratee
comparer "$rates" "$echecs_warn" "" "${rates} téléchargements en échec en ${echecs%.*} h : ${noms_rates}"
mesure file "$places"
mesure reste "$reste_mo" MB
mesure echecs "$rates" "" "$echecs_warn"
mesure place_libre "$libre" GB "$libre_warn" "$libre_crit"
mesure debit "$debit" B
conclure "version ${version}, ${places} téléchargement(s) en file, $(octets "$debit")/s, ${libre} Go libres$( (( serveurs == 0 )) && echo ", aucun serveur de nouvelles actif")"
