#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gcp_gke.sh
# Description : Surveille les grappes Google Kubernetes Engine : état, groupes
#               de nœuds et retard de version des nœuds
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_gcp_gke.sh [-p <valeur>] [-x <valeur>] [-u <valeur>]
#               [-v <n>] [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Kubernetes n'admet que trois versions mineures entre le plan de contrôle et
# les nœuds. Google met le premier à jour d'office ; un groupe de nœuds aux
# mises à jour coupées finit hors support.
#
# Rôle à donner au compte de service : Lecteur de grappes Kubernetes Engine
# (roles/container.clusterViewer).
#
# Clé JSON du compte de service (-C) : /etc/centreon/gcp_credentials.json, telle
# que Google la fournit, lisible du seul compte de supervision.
#
# Contrôles :
#   - Grappe en erreur ou dégradée → CRITICAL
#   - Groupe de nœuds en erreur → CRITICAL
#   - Anomalie relevée par Google : quota, zone saturée, compte de service
#     supprimé, autorité de certification proche de sa fin → WARNING
#   - Retard de version des nœuds
#   - Zone Google qui n'a pas répondu → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Groupe d'essai ignoré :
#   ./check_gcp_gke.sh -E '^labo/'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_gcp_gke.sh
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
ecart=2
exclusion=""
delai=10
fichier_creds="/etc/centreon/gcp_credentials.json"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Projet (défaut : celui de la clé du compte de service)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -u  Adresse unique des API, pour un relais interne (défaut : googleapis.com)
  -v  Versions mineures de retard des nœuds sur le plan de contrôle, WARNING
      (défaut 2 ; CRITICAL au-delà de 3)
  -E  Expression régulière des grappes et groupes à ignorer, « grappe/groupe »
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Clé JSON du compte de service (défaut /etc/centreon/gcp_credentials.json)
AIDE
}

while getopts "p:x:u:v:E:t:C:h" opt; do
    case $opt in
        p) projet="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        v) ecart="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in ecart delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq openssl; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="GKE"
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

base_url="${url:-https://container.googleapis.com}"
base_url=${base_url%/}
appel_json "/v1/projects/${projet}/locations/-/clusters" grappes
suivies=0; groupes=0
manquantes=$(jq -r '(.missingZones // []) | join(", ")' <<< "$grappes") || lecture_ratee
[[ -n "$manquantes" ]] && signaler $UNKNOWN "zone(s) sans réponse : ${manquantes}"
while IFS="$SEP" read -r nom statut message anomalies; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "${nom}/" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    case $statut in
        RUNNING|RECONCILING) ;;
        PROVISIONING|STOPPING) signaler $WARNING "${nom} : ${statut}" ;;
        *) signaler $CRITICAL "${nom} : ${statut}${message:+ (${message:0:120})}" ;;
    esac
    [[ -n "$anomalies" ]] && signaler $WARNING "${nom} : ${anomalies:0:160}"
done < <(jq -r '.clusters[]? | [.name, .status, (.statusMessage // ""), ([.conditions[]? | .message // .canonicalCode // .code] | join(", "))] | map(gsub("[\n\r]"; " ")) | join("\u001f")' <<< "$grappes")
wait $! || lecture_ratee
while IFS="$SEP" read -r nom statut version_noeuds retard anomalies; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    groupes=$((groupes + 1))
    case $statut in
        RUNNING|RECONCILING|PROVISIONING|STOPPING) ;;
        *) signaler $CRITICAL "groupe ${nom} : ${statut}${anomalies:+ (${anomalies:0:120})}" ;;
    esac
    if (( retard > 3 )); then signaler $CRITICAL "groupe ${nom} : version ${version_noeuds}, ${retard} versions mineures de retard, hors support"
    elif [[ -n "$ecart" ]] && (( retard >= ${ecart%.*} )); then signaler $WARNING "groupe ${nom} : version ${version_noeuds}, ${retard} versions mineures de retard"; fi
done < <(jq -r 'def mineure: split(".")[1] // "0" | tonumber; .clusters[]? | .name as $g | .currentMasterVersion as $m | .nodePools[]? | [$g + "/" + .name, .status, .version, (($m | mineure) - (.version | mineure) | tostring), ([.conditions[]? | .message // .canonicalCode // .code] | join(", "))] | map(gsub("[\n\r]"; " ")) | join("\u001f")' <<< "$grappes")
wait $! || lecture_ratee
(( suivies == 0 )) && signaler $UNKNOWN "aucune grappe dans ce projet"
mesure grappes "$suivies"
mesure groupes_de_noeuds "$groupes"
conclure "${suivies} grappe(s) et ${groupes} groupe(s) de nœuds en état"
