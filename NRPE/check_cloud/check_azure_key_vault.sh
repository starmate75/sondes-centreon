#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_azure_key_vault.sh
# Description : Prévient avant l'expiration des secrets, clés et certificats
#               rangés dans les coffres Azure Key Vault
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_azure_key_vault.sh [-x <valeur>] [-u <valeur>]
#               [-l <valeur>] [-g <valeur>] [-w <n>] [-c <n>] [-s] [-p <n>]
#               [-E <valeur>] [-t <n>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une application qui lit un secret expiré reçoit une erreur 403 : le message
# accuse les droits, jamais la date.
#
# Rôle Azure à donner à l'application : Lecteur (Reader) sur l'abonnement, et
# Key Vault Reader sur les coffres ; ce second rôle lit les dates sans donner
# accès aux valeurs.
#
# Contrôles :
#   - Secret, clé ou certificat bientôt expiré ou expiré
#   - Coffre illisible avec ce compte → UNKNOWN, sans masquer les autres
#     coffres
#   - Élément désactivé → ignoré
#
# Fichier d'identifiants (-C, défaut /etc/centreon/azure_credentials.conf) :
#   AZURE_TENANT_ID="00000000-0000-0000-0000-000000000000"
#   AZURE_CLIENT_ID="00000000-0000-0000-0000-000000000000"
#   AZURE_CLIENT_SECRET="xxxxxxxxxxxx"
#   AZURE_SUBSCRIPTION_ID="00000000-0000-0000-0000-000000000000"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec les secrets sans échéance :
#   ./check_azure_key_vault.sh -s -w 45
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_azure_key_vault.sh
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
jours_warn=30
jours_crit=7
sans_echeance=0
passe=30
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
  -w  Jours restants avant WARNING (défaut 30)
  -c  Jours restants avant CRITICAL (défaut 7)
  -s  Signaler les secrets et clés sans date d'expiration
  -p  Ne plus signaler ce qui a expiré depuis plus de N jours (défaut 30)
  -E  Expression régulière des éléments à ignorer, « coffre/nom »
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/azure_credentials.conf)
AIDE
}

while getopts "x:u:l:g:w:c:sp:E:t:C:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        l) connexion="$OPTARG" ;;
        g) groupe="$OPTARG" ;;
        w) jours_warn="$OPTARG" ;;
        c) jours_crit="$OPTARG" ;;
        s) sans_echeance=1 ;;
        p) passe="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours_warn jours_crit passe delai; do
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

prefixe="Key Vault"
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

jeton_azure "$base_url"

portee="/subscriptions/${AZURE_SUBSCRIPTION_ID}${groupe:+/resourceGroups/${groupe}}"
lire_azure "${portee}/providers/Microsoft.KeyVault/vaults?api-version=2023-07-01" coffres
mapfile -t liste < <(jq -r '.name + "\u001f" + (.properties.vaultUri | rtrimstr("/"))' <<< "$coffres")
(( ${#liste[@]} == 0 )) && { signaler $UNKNOWN "aucun coffre trouvé${groupe:+ dans ${groupe}}"; conclure ""; }

# Le contenu des coffres demande un jeton à part
jeton_azure "https://vault.azure.net"
elements=0; minimum=""
declare -A genres=([secrets]="secret" [keys]="clé" [certificates]="certificat")
for ligne in "${liste[@]}"; do
    coffre=${ligne%%"$SEP"*}
    base_url=${ligne#*"$SEP"}
    for famille in certificates secrets keys; do
        if ! lire_azure "/${famille}?api-version=7.4" contenu "401 403"; then
            signaler $UNKNOWN "coffre ${coffre} : lecture refusée (rôle ou réseau)"
            break
        fi
        while IFS="$SEP" read -r nom reste; do
            [[ -z "$nom" ]] && continue
            [[ -n "$exclusion" && "${coffre}/${nom}" =~ $exclusion ]] && continue
            elements=$((elements + 1))
            if [[ -z "$reste" ]]; then
                (( sans_echeance == 1 )) && signaler $WARNING "${coffre}/${nom} : ${genres[$famille]} sans échéance"
                continue
            fi
            if (( reste < 0 )); then
                (( -reste <= ${passe%.*} )) && signaler $CRITICAL "${coffre}/${nom} : ${genres[$famille]}, échéance passée depuis $((-reste)) j"
                continue
            fi
            [[ -z "$minimum" ]] && minimum=$reste
            (( reste < minimum )) && minimum=$reste
            comparer_bas "$reste" "$jours_warn" "$jours_crit" "${coffre}/${nom} : ${genres[$famille]}, échéance dans ${reste} j"
        done < <(jq -r 'select(.managed != true and .attributes.enabled != false) | (.id // .kid | split("/") | last) + "\u001f" + (if .attributes.exp then ((.attributes.exp - now) / 86400 | floor | tostring) else "" end)' <<< "$contenu")
        wait $! || lecture_ratee
    done
done
mesure coffres "${#liste[@]}"
mesure elements "$elements"
[[ -n "$minimum" ]] && perfdata+="'jours_restants_minimum'=${minimum};${jours_warn}:;${jours_crit}: "
conclure "${#liste[@]} coffre(s), ${elements} élément(s)${minimum:+, prochaine expiration dans ${minimum} j}"
