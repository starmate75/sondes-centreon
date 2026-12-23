#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_azure_app_service.sh
# Description : Surveille les applications Azure App Service et Functions :
#               état, part d'erreurs 5xx, temps de réponse et contrôle de santé
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_azure_app_service.sh [-x <valeur>] [-u <valeur>]
#               [-l <valeur>] [-g <valeur>] [-w <n>] [-c <n>] [-r <n>] [-R <n>]
#               [-n <n>] [-m <n>] [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une application au quota dépassé (paliers Free et Shared) est arrêtée par
# Azure jusqu'au lendemain, sans changer d'état dans le portail.
#
# Rôle Azure à donner à l'application : Lecteur (Reader) sur l'abonnement ou le
# groupe de ressources.
#
# Contrôles :
#   - Application arrêtée → WARNING ; quota dépassé ou disponibilité réduite →
#     CRITICAL
#   - Part de réponses 5xx et temps de réponse moyen
#   - Instances jugées saines par le contrôle de santé d'App Service, s'il est
#     réglé
#
# Fichier d'identifiants (-C, défaut /etc/centreon/azure_credentials.conf) :
#   AZURE_TENANT_ID="00000000-0000-0000-0000-000000000000"
#   AZURE_CLIENT_ID="00000000-0000-0000-0000-000000000000"
#   AZURE_CLIENT_SECRET="xxxxxxxxxxxx"
#   AZURE_SUBSCRIPTION_ID="00000000-0000-0000-0000-000000000000"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Applications de production, sur une heure :
#   ./check_azure_app_service.sh -g rg-production -m 60
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_azure_app_service.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

relais=""
url="https://management.azure.com"
connexion="https://login.microsoftonline.com"
groupe=""
erreur_warn=5
erreur_crit=20
reponse_warn=5
reponse_crit=15
minimum=20
minutes=30
exclusion=""
delai=10
fichier_creds="/etc/centreon/azure_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse de l'API (défaut https://management.azure.com)
  -l  Adresse de connexion Entra ID (défaut https://login.microsoftonline.com)
  -g  Groupe de ressources (défaut : tout l'abonnement)
  -w  Réponses 5xx en %, WARNING (défaut 5)
  -c  Réponses 5xx en %, CRITICAL (défaut 20)
  -r  Temps de réponse moyen en secondes, WARNING (défaut 5)
  -R  Temps de réponse moyen en secondes, CRITICAL (défaut 15)
  -n  Requêtes sous lesquelles la part d'erreurs n'est pas jugée (défaut 20)
  -m  Durée observée en minutes (défaut 30)
  -E  Expression régulière des applications à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/azure_credentials.conf)
AIDE
}

while getopts "x:u:l:g:w:c:r:R:n:m:E:t:C:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        l) connexion="$OPTARG" ;;
        g) groupe="$OPTARG" ;;
        w) erreur_warn="$OPTARG" ;;
        c) erreur_crit="$OPTARG" ;;
        r) reponse_warn="$OPTARG" ;;
        R) reponse_crit="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in erreur_warn erreur_crit reponse_warn reponse_crit minimum minutes delai; do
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
for variable in AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET AZURE_SUBSCRIPTION_ID; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

prefixe="App Service"
base_url="${url%/}"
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

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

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

# Obtient un jeton Azure Resource Manager ($1 : ressource visée) et l'ajoute aux
# en-têtes. Le secret ne passe que par la configuration curl
jeton_azure() {
    local reponse_jeton acces adresse_api=$base_url secret=${AZURE_CLIENT_SECRET//\\/\\\\}
    base_url="${connexion%/}"
    printf 'data-urlencode = "client_secret=%s"\n' "${secret//\"/\\\"}" > "$config_curl"
    appel_json "/${AZURE_TENANT_ID}/oauth2/v2.0/token" reponse_jeton "400 401" -d "client_id=${AZURE_CLIENT_ID}" -d grant_type=client_credentials --data-urlencode "scope=$1/.default"
    : > "$config_curl"
    acces=$(jq -r '.access_token // empty' <<< "$reponse_jeton")
    if [[ -z "$acces" ]]; then
        echo "UNKNOWN - ${prefixe} : connexion refusée par Entra ID ($(jq -r '.error_description // .error // "sans motif"' <<< "$reponse_jeton" | tr '|\r\n' '/  ' | cut -c1-150))"
        exit $UNKNOWN
    fi
    base_url=$adresse_api
    entete_curl "Authorization: Bearer ${acces}"
}

# Lit une collection Azure, toutes pages réunies, dans la variable nommée $2
# (une ligne JSON par élément). $3 : codes HTTP tolérés, qui rendent un échec
lire_azure() {
    local route=$1 page tout=""
    while [[ -n "$route" ]]; do
        appel_json "$route" page "${3:-}"
        [[ "$code_http" == "200" ]] || return 1
        jq -e '.value | type == "array"' <<< "$page" >/dev/null || lecture_ratee
        tout+="$(jq -c '.value[]' <<< "$page")"$'\n'
        route=$(jq -r '.nextLink // empty' <<< "$page")
        [[ -z "$route" ]] && break
        # Le jeton ne part jamais vers une autre adresse que celle de l'API
        [[ "$route" == "$base_url"/* ]] || { echo "UNKNOWN - ${prefixe} : page suivante hors de ${base_url}"; exit $UNKNOWN; }
        route=${route#"$base_url"}
    done
    printf -v "$2" '%s' "$tout"
}

# Lit des mesures Azure Monitor dans le tableau « mesures », clé « ressource/mesure ».
# $1 mesures séparées par des virgules, $2 agrégation (Average, Maximum : dernière
# valeur ; Total : cumul), $3 minutes à couvrir. Entrée : un identifiant de ressource
# par ligne. Une mesure qui n'existe pas pour ce palier reste absente
declare -A mesures=()
lire_mesures_azure() {
    local -a ressources_mesure=()
    local rang_mesure debut_mesure fin_mesure cle_mesure valeur_mesure
    mapfile -t ressources_mesure < <(grep .)
    (( ${#ressources_mesure[@]} == 0 )) && return 0
    fin_mesure=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    debut_mesure=$(date -u -d "-$3 minutes" +%Y-%m-%dT%H:%M:%SZ)
    appel_lot < <(for rang_mesure in "${!ressources_mesure[@]}"; do
        printf 'mesure.%s %s/providers/Microsoft.Insights/metrics?api-version=2023-10-01&metricnames=%s&aggregation=%s&interval=PT5M&timespan=%s/%s\n' "$rang_mesure" "${ressources_mesure[$rang_mesure]// /%20}" "$1" "$2" "$debut_mesure" "$fin_mesure"
    done)
    for rang_mesure in "${!ressources_mesure[@]}"; do
        if ! jq -e '.value | type == "array"' "${dossier}/mesure.${rang_mesure}" >/dev/null 2>&1; then
            signaler $UNKNOWN "mesures de ${ressources_mesure[$rang_mesure]##*/} illisibles ($(jq -r '.error.code // .code // "sans réponse"' "${dossier}/mesure.${rang_mesure}" 2>/dev/null || echo "sans réponse"))"
            continue
        fi
        while IFS="$SEP" read -r cle_mesure valeur_mesure; do
            [[ -n "$cle_mesure" ]] && mesures["${ressources_mesure[$rang_mesure]}/${cle_mesure}"]=$valeur_mesure
        done < <(jq -r --arg a "${2,,}" '.value[] | .name.value as $n | [.timeseries[]?.data[]? | .[$a] | select(. != null)] | select(length > 0)
            | $n + "\u001f" + ((if $a == "total" then add else last end) * 100 | round / 100 | tostring)' "${dossier}/mesure.${rang_mesure}")
        wait $! || lecture_ratee
    done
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

jeton_azure "$base_url"

portee="/subscriptions/${AZURE_SUBSCRIPTION_ID}${groupe:+/resourceGroups/${groupe}}"
lire_azure "${portee}/providers/Microsoft.Web/sites?api-version=2024-11-01" sites
suivies=0
actives=""
while IFS="$SEP" read -r id nom statut disponible quota; do
    [[ -z "$id" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    [[ "$quota" == "Exceeded" ]] && signaler $CRITICAL "${nom} : quota dépassé, application arrêtée par Azure"
    [[ "$disponible" == "Limited" || "$disponible" == "DisasterRecoveryMode" ]] && signaler $CRITICAL "${nom} : disponibilité réduite (${disponible})"
    if [[ "$statut" != "Running" ]]; then signaler $WARNING "${nom} : ${statut}"; continue; fi
    actives+="${id}"$'\n'
done < <(jq -r '[.id, .name, .properties.state // "Unknown", .properties.availabilityState // "", .properties.usageState // ""] | join("\u001f")' <<< "$sites")
wait $! || lecture_ratee
(( suivies == 0 )) && { signaler $UNKNOWN "aucune application trouvée${groupe:+ dans ${groupe}}"; conclure ""; }

lire_mesures_azure Requests,Http5xx Total "${minutes%.*}" <<< "$actives"
lire_mesures_azure HttpResponseTime,HealthCheckStatus Average "${minutes%.*}" <<< "$actives"
requetes=0; erreurs=0
while read -r id; do
    [[ -z "$id" ]] && continue
    nom=${id##*/}
    n=${mesures["${id}/Requests"]:-0}; e=${mesures["${id}/Http5xx"]:-0}
    n=${n%.*}; e=${e%.*}
    requetes=$((requetes + n)); erreurs=$((erreurs + e))
    if (( e > 0 && n >= ${minimum%.*} )); then
        part=$(pourcent "$e" "$n")
        comparer "$part" "$erreur_warn" "$erreur_crit" "${nom} : ${part} % de réponses 5xx (${e} sur ${n})"
    fi
    temps=${mesures["${id}/HttpResponseTime"]:-}
    if [[ -n "$temps" ]]; then
        comparer "$temps" "$reponse_warn" "$reponse_crit" "${nom} : réponse en ${temps} s"
        mesure "reponse_${nom}" "$temps" s "$reponse_warn" "$reponse_crit"
    fi
    saines=${mesures["${id}/HealthCheckStatus"]:-}
    if [[ "$saines" == "0" ]]; then signaler $CRITICAL "${nom} : contrôle de santé en échec sur toutes les instances"
    elif [[ -n "$saines" ]]; then comparer_bas "$saines" 100 "" "${nom} : ${saines} % des instances saines"; fi
done <<< "$actives"
mesure requetes "$requetes"
mesure erreurs_5xx "$erreurs"
conclure "${suivies} application(s), ${requetes} requête(s) en ${minutes%.*} min dont ${erreurs} en erreur 5xx"
