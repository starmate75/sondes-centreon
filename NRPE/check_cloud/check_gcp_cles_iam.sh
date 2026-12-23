#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gcp_cles_iam.sh
# Description : Repère les clés de comptes de service Google Cloud trop
#               anciennes, proches de leur fin ou divulguées
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_gcp_cles_iam.sh [-p <valeur>] [-x <valeur>]
#               [-u <valeur>] [-w <n>] [-c <n>] [-j <n>] [-E <valeur>] [-t <n>]
#               [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une clé de compte de service n'expire pas par défaut et donne ses droits à
# quiconque possède le fichier. Seules les clés créées par vous sont lues ;
# celles que Google gère tournent d'elles-mêmes.
#
# Rôle à donner au compte de service : Lecteur de comptes de service
# (roles/iam.serviceAccountViewer).
#
# Clé JSON du compte de service (-C) : /etc/centreon/gcp_credentials.json, telle
# que Google la fournit, lisible du seul compte de supervision.
#
# Contrôles :
#   - Clé active trop ancienne
#   - Clé désactivée par Google car divulguée → CRITICAL
#   - Clé à durée limitée proche de sa fin → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Rotation tous les six mois :
#   ./check_gcp_cles_iam.sh -w 180 -c 270
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gcp_cles_iam.sh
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
jours_warn=90
jours_crit=365
preavis=15
exclusion=""
delai=10
fichier_creds="/etc/centreon/gcp_credentials.json"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Projet (défaut : celui de la clé du compte de service)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse unique des API, pour un relais interne (défaut : googleapis.com)
  -w  Âge d'une clé en jours, WARNING (défaut 90)
  -c  Âge d'une clé en jours, CRITICAL (défaut 365)
  -j  Jours avant l'expiration d'une clé qui en a une, WARNING (défaut 15)
  -E  Expression régulière des comptes à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Clé JSON du compte de service (défaut /etc/centreon/gcp_credentials.json)
AIDE
}

while getopts "p:x:u:w:c:j:E:t:C:h" opt; do
    case $opt in
        p) projet="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        w) jours_warn="$OPTARG" ;;
        c) jours_crit="$OPTARG" ;;
        j) preavis="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours_warn jours_crit preavis delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq openssl; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Clés IAM"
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

# Fonction jq : âge d'une date Kubernetes, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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

# Lit plusieurs routes à la fois, huit au plus. Entrée : « nom route » par ligne ;
# chaque réponse est rangée dans un fichier de ce nom, dans « dossier »
appel_lot() {
    local nom_lot route_lot reste_lot=$((BUDGET - SECONDS))
    (( reste_lot < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    while read -r nom_lot route_lot; do
        [[ -n "$nom_lot" ]] && printf 'url = "%s%s"\noutput = "%s/%s"\n' "$base_url" "$route_lot" "$dossier" "$nom_lot"
    done > "${dossier}/.liste"
    [[ -s "${dossier}/.liste" ]] || return 0
    curl -s --parallel --parallel-max 8 --max-time "$reste_lot" "${options_curl[@]}" --config "${dossier}/.liste" 2>/dev/null
    return 0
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

lire_google iam "/v1/projects/${projet}/serviceAccounts?pageSize=100" accounts comptes
mapfile -t liste < <(jq -r 'select(.disabled != true) | .email' <<< "$comptes")
(( ${#liste[@]} == 0 )) && { signaler $UNKNOWN "aucun compte de service actif dans ce projet"; conclure ""; }
appel_lot < <(for i in "${!liste[@]}"; do printf 'cles.%s /v1/projects/%s/serviceAccounts/%s/keys?keyTypes=USER_MANAGED\n' "$i" "$projet" "${liste[$i]}"; done)
cles=0; plus_vieille=0; suivis=0
for i in "${!liste[@]}"; do
    compte=${liste[$i]%%@*}
    [[ -n "$exclusion" && "${liste[$i]}" =~ $exclusion ]] && continue
    suivis=$((suivis + 1))
    if ! jq -e 'type == "object" and (has("error") | not)' "${dossier}/cles.${i}" >/dev/null 2>&1; then
        signaler $UNKNOWN "${compte} : clés illisibles"
        continue
    fi
    while IFS="$SEP" read -r cle desactivee motif age reste; do
        [[ -z "$cle" ]] && continue
        [[ "$motif" =~ EXPOSED|COMPROMISE ]] && signaler $CRITICAL "${compte} : clé ${cle:0:8} divulguée, désactivée par Google"
        [[ "$desactivee" == "true" ]] && continue
        cles=$((cles + 1))
        (( age > plus_vieille )) && plus_vieille=$age
        comparer "$age" "$jours_warn" "$jours_crit" "${compte} : clé ${cle:0:8} de ${age} j"
        if [[ -n "$preavis" ]] && (( reste < ${preavis%.*} )); then signaler $WARNING "${compte} : clé ${cle:0:8} expirant dans ${reste} j"; fi
    done < <(jq -r "$DATES"'.keys[]? | [(.name | split("/") | last), (.disabled // false | tostring), .disableReason // "", (.validAfterTime | age / 86400 | floor | tostring), (if .validBeforeTime then (.validBeforeTime | -(age) / 86400 | floor | tostring) else "99999" end)] | join("\u001f")' "${dossier}/cles.${i}")
    wait $! || lecture_ratee
done
mesure comptes "$suivis"
mesure cles "$cles"
mesure cle_la_plus_ancienne "$plus_vieille" "" "$jours_warn" "$jours_crit"
conclure "${suivis} compte(s) de service, ${cles} clé(s) créée(s) par vous, la plus ancienne de ${plus_vieille} j"
