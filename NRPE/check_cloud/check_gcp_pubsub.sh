#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gcp_pubsub.sh
# Description : Surveille les abonnements Google Pub/Sub : âge du plus vieux
#               message non traité, messages en attente et abonnements
#               orphelins
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_gcp_pubsub.sh [-p <valeur>] [-x <valeur>] [-u <valeur>]
#               [-w <n>] [-c <n>] [-n <n>] [-N <n>] [-E <valeur>] [-t <n>]
#               [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Pub/Sub garde un message sept jours par défaut, puis le jette sans rien dire
# : un consommateur en panne une semaine perd des données.
#
# Rôle à donner au compte de service : Lecteur Pub/Sub (roles/pubsub.viewer) et
# Lecteur Monitoring (roles/monitoring.viewer).
#
# Clé JSON du compte de service (-C) : /etc/centreon/gcp_credentials.json, telle
# que Google la fournit, lisible du seul compte de supervision.
#
# Contrôles :
#   - Âge du plus vieux message non acquitté
#   - Messages en attente, si un seuil est donné
#   - Abonnement dont le sujet a été supprimé, ou détaché → WARNING
#   - Destination en erreur (BigQuery, Cloud Storage) → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Abonnements de rebut ignorés :
#   ./check_gcp_pubsub.sh -E 'rebut|dead'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gcp_pubsub.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

projet=""
relais=""
url=""
age_warn=900
age_crit=3600
attente_warn=""
attente_crit=""
exclusion=""
delai=10
fichier_creds="/etc/centreon/gcp_credentials.json"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Projet (défaut : celui de la clé du compte de service)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse unique des API, pour un relais interne (défaut : googleapis.com)
  -w  Âge du plus vieux message non acquitté en secondes, WARNING (défaut 900)
  -c  Âge du plus vieux message non acquitté en secondes, CRITICAL (défaut
      3600)
  -n  Messages en attente dans un abonnement, WARNING
  -N  Messages en attente dans un abonnement, CRITICAL
  -E  Expression régulière des abonnements à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Clé JSON du compte de service (défaut /etc/centreon/gcp_credentials.json)
AIDE
}

while getopts "p:x:u:w:c:n:N:E:t:C:h" opt; do
    case $opt in
        p) projet="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        w) age_warn="$OPTARG" ;;
        c) age_crit="$OPTARG" ;;
        n) attente_warn="$OPTARG" ;;
        N) attente_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_warn age_crit attente_warn attente_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq openssl; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Pub/Sub"
[[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} introuvable ou illisible par $(id -un)"; exit $UNKNOWN; }
jq -e '.client_email and .private_key' "$fichier_creds" >/dev/null 2>&1 || { echo "UNKNOWN - ${fichier_creds} : clé JSON d'un compte de service attendue"; exit $UNKNOWN; }
[[ -z "$projet" ]] && projet=$(jq -r '.project_id // empty' "$fichier_creds")
[[ -n "$projet" ]] || { echo "UNKNOWN - Projet manquant (-p)"; exit $UNKNOWN; }
prefixe+=" ${projet}"
base_url=""
options_curl=(-A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$dossier"' EXIT
config_curl="${dossier}/.curl"
: > "$config_curl"
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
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
        echo "UNKNOWN - ${prefixe} : API injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), rôle du compte ou quota à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, ressource introuvable ou API non activée"; exit $UNKNOWN ;;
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

base64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# Signe une demande avec la clé du compte de service, l'échange contre un jeton et
# l'ajoute aux en-têtes. La clé privée ne passe que par un descripteur de fichier
jeton_google() {
    local reponse_jeton acces demande signature adresse_jeton instant_jeton
    instant_jeton=$(date +%s)
    adresse_jeton=$(jq -r '.token_uri // "https://oauth2.googleapis.com/token"' "$fichier_creds")
    demande="$(printf '{"alg":"RS256","typ":"JWT"}' | base64url).$(jq -cj --argjson t "$instant_jeton" --arg a "$adresse_jeton" '{iss: .client_email, scope: "https://www.googleapis.com/auth/cloud-platform.read-only", aud: $a, iat: $t, exp: ($t + 600)}' "$fichier_creds" | base64url)"
    signature=$(printf '%s' "$demande" | openssl dgst -sha256 -sign <(jq -r '.private_key' "$fichier_creds") 2>/dev/null | base64url)
    [[ -n "$signature" ]] || { echo "UNKNOWN - ${prefixe} : clé privée inutilisable dans ${fichier_creds}"; exit $UNKNOWN; }
    printf 'data-urlencode = "assertion=%s"\n' "${demande}.${signature}" > "$config_curl"
    base_url=$adresse_jeton
    appel_json "" reponse_jeton "400 401" --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer"
    : > "$config_curl"
    acces=$(jq -r '.access_token // empty' <<< "$reponse_jeton")
    if [[ -z "$acces" ]]; then
        echo "UNKNOWN - ${prefixe} : connexion refusée par Google ($(jq -r '.error_description // .error // "sans motif"' <<< "$reponse_jeton" | tr '|\r\n' '/  ' | cut -c1-150))"
        exit $UNKNOWN
    fi
    entete_curl "Authorization: Bearer ${acces}"
}

# Lit une route de l'API Google nommée $1, toutes pages réunies, et range les
# éléments du champ $3 dans la variable nommée $4 (une ligne JSON par élément)
lire_google() {
    local page suite="" separateur="?" tout=""
    base_url="${url:-https://$1.googleapis.com}"
    base_url=${base_url%/}
    [[ "$2" == *"?"* ]] && separateur="&"
    while :; do
        appel_json "$2${suite:+${separateur}pageToken=${suite}}" page
        jq -e 'type == "object"' <<< "$page" >/dev/null || lecture_ratee
        tout+="$(jq -c --arg c "$3" '.[$c][]?' <<< "$page")"$'\n'
        suite=$(jq -r '.nextPageToken // "" | @uri' <<< "$page")
        [[ -z "$suite" ]] && break
    done
    printf -v "$4" '%s' "$tout"
}

# Lit une mesure Cloud Monitoring dans le tableau « mesures », clé « $3/étiquette ».
# $1 mesure, $2 étiquette de ressource, $3 nom donné, $4 minutes à couvrir ; seule la
# valeur la plus récente est gardée
declare -A mesures=()
lire_mesures_google() {
    local series cle_mesure valeur_mesure filtre
    filtre=$(jq -rn --arg m "$1" '"metric.type=\"" + $m + "\"" | @uri')
    lire_google monitoring "/v3/projects/${projet}/timeSeries?filter=${filtre}&interval.startTime=$(date -u -d "-$4 minutes" +%Y-%m-%dT%H:%M:%SZ)&interval.endTime=$(date -u +%Y-%m-%dT%H:%M:%SZ)" timeSeries series
    while IFS="$SEP" read -r cle_mesure valeur_mesure; do
        [[ -n "$cle_mesure" ]] && mesures["$3/${cle_mesure}"]=$valeur_mesure
    done < <(jq -r --arg e "$2" '(.resource.labels[$e] // empty) + "\u001f" + (.points[0].value | (.doubleValue // .int64Value // 0) | tonumber * 10000 | round / 10000 | tostring)' <<< "$series")
    wait $! || lecture_ratee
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

jeton_google

lire_google pubsub "/v1/projects/${projet}/subscriptions?pageSize=1000" subscriptions abonnements
suivis=()
while IFS="$SEP" read -r nom sujet statut detache; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivis+=("$nom")
    if [[ "$detache" == "true" ]]; then signaler $WARNING "${nom} : détaché de son sujet"
    elif [[ "$sujet" == "_deleted-topic_" ]]; then signaler $WARNING "${nom} : son sujet a été supprimé"; fi
    [[ "$statut" == "RESOURCE_ERROR" ]] && signaler $CRITICAL "${nom} : destination en erreur"
done < <(jq -r '[(.name | split("/") | last), .topic // "", .state // "", (.detached // false | tostring)] | join("\u001f")' <<< "$abonnements")
wait $! || lecture_ratee
(( ${#suivis[@]} == 0 )) && { signaler $UNKNOWN "aucun abonnement dans ce projet"; conclure ""; }

lire_mesures_google pubsub.googleapis.com/subscription/oldest_unacked_message_age subscription_id age 10
lire_mesures_google pubsub.googleapis.com/subscription/num_undelivered_messages subscription_id attente 10
total=0; plus_vieux=0; muets=0
for nom in "${suivis[@]}"; do
    age=${mesures["age/${nom}"]:-}; attente=${mesures["attente/${nom}"]:-}
    [[ -z "${age}${attente}" ]] && muets=$((muets + 1))
    age=${age:-0}; attente=${attente:-0}
    age=${age%.*}; attente=${attente%.*}
    total=$((total + attente))
    (( age > plus_vieux )) && plus_vieux=$age
    comparer "$age" "$age_warn" "$age_crit" "${nom} : message non traité depuis ${age} s"
    [[ -n "${attente_warn}${attente_crit}" ]] && comparer "$attente" "$attente_warn" "$attente_crit" "${nom} : ${attente} messages en attente"
done
mesure messages_en_attente "$total"
mesure age_maximal "$plus_vieux" s "$age_warn" "$age_crit"
conclure "${#suivis[@]} abonnement(s), ${total} message(s) en attente, le plus vieux depuis $(duree "$plus_vieux")$( ((muets > 0)) && echo ", ${muets} sans mesure")"
