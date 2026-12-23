#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gcp_sql.sh
# Description : Surveille les instances Google Cloud SQL : état, disque,
#               processeur et sauvegardes automatiques
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_gcp_sql.sh [-p <valeur>] [-x <valeur>] [-u <valeur>]
#               [-w <n>] [-c <n>] [-m <n>] [-M <n>] [-a <n>] [-A <n>]
#               [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Google suspend une instance dont la facturation ou la clé de chiffrement pose
# problème : elle garde ses données mais ne répond plus.
#
# Rôle à donner au compte de service : Lecteur Cloud SQL
# (roles/cloudsql.viewer) et Lecteur Monitoring (roles/monitoring.viewer).
#
# Clé JSON du compte de service (-C) : /etc/centreon/gcp_credentials.json, telle
# que Google la fournit, lisible du seul compte de supervision.
#
# Contrôles :
#   - Instance en échec ou suspendue → CRITICAL ; en maintenance → WARNING ;
#     arrêtée volontairement → rien
#   - Remplissage du disque et processeur
#   - Sauvegardes automatiques coupées → WARNING ; dernière sauvegarde réussie
#     trop ancienne
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un autre projet que celui de la clé :
#   ./check_gcp_sql.sh -p production-123456
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gcp_sql.sh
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
disque_warn=80
disque_crit=90
cpu_warn=85
cpu_crit=95
age_warn=26
age_crit=50
exclusion=""
delai=10
fichier_creds="/etc/centreon/gcp_credentials.json"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Projet (défaut : celui de la clé du compte de service)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse unique des API, pour un relais interne (défaut : googleapis.com)
  -w  Remplissage du disque en %, WARNING (défaut 80)
  -c  Remplissage du disque en %, CRITICAL (défaut 90)
  -m  Processeur en %, WARNING (défaut 85)
  -M  Processeur en %, CRITICAL (défaut 95)
  -a  Âge de la dernière sauvegarde réussie en heures, WARNING (défaut 26)
  -A  Âge de la dernière sauvegarde réussie en heures, CRITICAL (défaut 50)
  -E  Expression régulière des instances à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Clé JSON du compte de service (défaut /etc/centreon/gcp_credentials.json)
AIDE
}

while getopts "p:x:u:w:c:m:M:a:A:E:t:C:h" opt; do
    case $opt in
        p) projet="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        w) disque_warn="$OPTARG" ;;
        c) disque_crit="$OPTARG" ;;
        m) cpu_warn="$OPTARG" ;;
        M) cpu_crit="$OPTARG" ;;
        a) age_warn="$OPTARG" ;;
        A) age_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in disque_warn disque_crit cpu_warn cpu_crit age_warn age_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq openssl; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Cloud SQL"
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

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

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

lire_google sqladmin "/v1/projects/${projet}/instances" items instances
suivies=0; arretees=0
declare -A sauvegardees=()
actives=()
while IFS="$SEP" read -r nom statut politique sauvegarde genre motif creation; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    case $statut in
        RUNNABLE) if [[ "$politique" == "NEVER" ]]; then arretees=$((arretees + 1)); continue; fi ;;
        STOPPED) arretees=$((arretees + 1)); continue ;;
        PENDING_CREATE|PENDING_DELETE|MAINTENANCE|ONLINE_MAINTENANCE|REPAIRING) signaler $WARNING "${nom} : ${statut}" ;;
        *) signaler $CRITICAL "${nom} : ${statut}${motif:+ (${motif})}" ;;
    esac
    actives+=("$nom")
    # Un réplica n'a pas de sauvegarde à lui
    [[ "$genre" == "CLOUD_SQL_INSTANCE" ]] || continue
    if [[ "$sauvegarde" == "true" ]]; then sauvegardees["$nom"]=$creation
    else signaler $WARNING "${nom} : sauvegardes automatiques coupées"; fi
done < <(jq -r "$DATES"'[.name, .state, .settings.activationPolicy // "", (.settings.backupConfiguration.enabled // false | tostring), .instanceType // "", ((.suspensionReason // []) | join(", ")), (if .createTime then (.createTime | age | tostring) else "" end)] | join("\u001f")' <<< "$instances")
wait $! || lecture_ratee
(( suivies == 0 )) && { signaler $UNKNOWN "aucune instance dans ce projet"; conclure ""; }

if (( ${#sauvegardees[@]} > 0 )); then
    appel_lot < <(for nom in "${!sauvegardees[@]}"; do printf 'sauvegarde.%s /v1/projects/%s/instances/%s/backupRuns?maxResults=20\n' "$nom" "$projet" "$nom"; done)
    for nom in "${!sauvegardees[@]}"; do
        reponse="${dossier}/sauvegarde.${nom}"
        if ! jq -e 'type == "object" and (has("error") | not)' "$reponse" >/dev/null 2>&1; then signaler $UNKNOWN "${nom} : sauvegardes illisibles"; continue; fi
        age=$(jq -r "$DATES"'[.items[]? | select(.status == "SUCCESSFUL" and .endTime) | .endTime | age] | min // empty' "$reponse") || lecture_ratee
        if [[ -z "$age" ]]; then
            # Une instance du jour attend encore sa première fenêtre
            age=${sauvegardees["$nom"]:-0}
            comparer "$((age / 3600))" "$age_warn" "$age_crit" "${nom} : aucune sauvegarde réussie en $((age / 3600)) h"
            continue
        fi
        comparer "$((age / 3600))" "$age_warn" "$age_crit" "${nom} : dernière sauvegarde réussie il y a $((age / 3600)) h"
        mesure "age_sauvegarde_${nom}" "$((age / 3600))" "" "$age_warn" "$age_crit"
    done
fi

lire_mesures_google cloudsql.googleapis.com/database/disk/utilization database_id disque 15
lire_mesures_google cloudsql.googleapis.com/database/cpu/utilization database_id cpu 15
for nom in "${actives[@]}"; do
    for famille in disque cpu; do
        valeur=${mesures["${famille}/${projet}:${nom}"]:-}
        [[ -z "$valeur" ]] && continue
        valeur=$(pourcent "$valeur" 1)
        if [[ "$famille" == "disque" ]]; then
            comparer "$valeur" "$disque_warn" "$disque_crit" "${nom} : disque rempli à ${valeur} %"
            mesure "disque_${nom}" "$valeur" % "$disque_warn" "$disque_crit"
        else
            comparer "$valeur" "$cpu_warn" "$cpu_crit" "${nom} : processeur à ${valeur} %"
            mesure "processeur_${nom}" "$valeur" % "$cpu_warn" "$cpu_crit"
        fi
    done
done
conclure "${suivies} instance(s)$( ((arretees > 0)) && echo ", ${arretees} arrêtée(s)")"
