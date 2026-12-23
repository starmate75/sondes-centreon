#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_azure_sante.sh
# Description : Sépare les pannes d'Azure des vôtres : ressources déclarées
#               indisponibles par la plateforme, incidents et maintenances
#               annoncés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_azure_sante.sh [-x <valeur>] [-u <valeur>]
#               [-l <valeur>] [-g <valeur>] [-m] [-E <valeur>] [-t <n>]
#               [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Lit Azure Resource Health et Service Health. Une ressource arrêtée par un
# utilisateur n'est pas une panne : elle n'est pas signalée.
#
# Rôle Azure à donner à l'application : Lecteur (Reader) sur l'abonnement.
#
# Contrôles :
#   - Ressource indisponible du fait d'Azure → CRITICAL, dégradée → WARNING
#   - Incident de service en cours qui touche l'abonnement → CRITICAL
#   - Avis de sécurité en cours → WARNING
#   - Maintenance et avis d'évolution (-m) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/azure_credentials.conf) :
#   AZURE_TENANT_ID="00000000-0000-0000-0000-000000000000"
#   AZURE_CLIENT_ID="00000000-0000-0000-0000-000000000000"
#   AZURE_CLIENT_SECRET="xxxxxxxxxxxx"
#   AZURE_SUBSCRIPTION_ID="00000000-0000-0000-0000-000000000000"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec les maintenances annoncées :
#   ./check_azure_sante.sh -m
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_azure_sante.sh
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
maintenances=0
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
  -m  Signaler aussi les maintenances et avis d'évolution annoncés
  -E  Expression régulière des ressources à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/azure_credentials.conf)
AIDE
}

while getopts "x:u:l:g:mE:t:C:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        u) url="$OPTARG" ;;
        l) connexion="$OPTARG" ;;
        g) groupe="$OPTARG" ;;
        m) maintenances=1 ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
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

prefixe="Santé Azure"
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
lire_azure "${portee}/providers/Microsoft.ResourceHealth/availabilityStatuses?api-version=2025-05-01" statuts
suivies=0; touchees=0
while IFS="$SEP" read -r id statut origine titre; do
    [[ -z "$id" ]] && continue
    nom=${id%/providers/Microsoft.ResourceHealth/*}
    nom=${nom##*/}
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    [[ "$origine" =~ [Uu]ser|[Cc]ustomer ]] && continue
    case $statut in
        Unavailable) touchees=$((touchees + 1)); signaler $CRITICAL "${nom} indisponible${titre:+ (${titre})}" ;;
        Degraded) touchees=$((touchees + 1)); signaler $WARNING "${nom} dégradée${titre:+ (${titre})}" ;;
    esac
done < <(jq -r '[.id, .properties.availabilityState // "", ((.properties.reasonType // "") + " " + (.properties.context // "")), .properties.title // ""] | join("\u001f")' <<< "$statuts")
wait $! || lecture_ratee

lire_azure "/subscriptions/${AZURE_SUBSCRIPTION_ID}/providers/Microsoft.ResourceHealth/events?api-version=2025-05-01" evenements
incidents=0; annonces=0
while IFS="$SEP" read -r genre titre; do
    [[ -z "$genre" ]] && continue
    case $genre in
        ServiceIssue) incidents=$((incidents + 1)); signaler $CRITICAL "incident Azure : ${titre}" ;;
        SecurityAdvisory) annonces=$((annonces + 1)); signaler $WARNING "avis de sécurité Azure : ${titre}" ;;
        PlannedMaintenance|HealthAdvisory)
            annonces=$((annonces + 1))
            if (( maintenances == 1 )); then signaler $WARNING "$([[ "$genre" == "HealthAdvisory" ]] && echo "avis" || echo "maintenance") Azure : ${titre}"; fi ;;
    esac
done < <(jq -r 'select(.properties.status == "Active") | .properties.eventType + "\u001f" + (.properties.title // "sans titre")' <<< "$evenements")
wait $! || lecture_ratee
(( suivies == 0 && etat == OK )) && signaler $UNKNOWN "aucune ressource suivie par Azure${groupe:+ dans ${groupe}}"
mesure ressources "$suivies"
mesure ressources_touchees "$touchees"
mesure incidents "$incidents"
mesure annonces "$annonces"
conclure "${suivies} ressource(s) suivie(s) par Azure, aucun incident en cours$( ((annonces > 0)) && echo ", ${annonces} annonce(s)")"
