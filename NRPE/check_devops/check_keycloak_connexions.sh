#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_keycloak_connexions.sh
# Description : Repère les rafales de connexions en échec dans un royaume
#               Keycloak, par compte visé et par adresse d'origine
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_keycloak_connexions.sh <ip> [-p <n>] [-S] [-k]
#               [-r <valeur>] [-m <n>] [-w <n>] [-c <n>] [-b <valeur>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Compter tous les échecs ne dit rien : une attaque se voit à leur
# concentration, sur un compte (force brute) ou depuis une adresse (essai de
# comptes volés). La sonde regroupe donc les événements LOGIN_ERROR des deux
# façons. L'enregistrement des événements doit être actif dans le royaume.
#
# Contrôles :
#   - échecs d'un même compte ou d'une même adresse ≥ -w / -c sur la période
#     (défaut 10 / 50 en 15 min)
#   - enregistrement des événements désactivé → UNKNOWN
#   - protection contre la force brute désactivée : signalée dans le texte
#
# Fichier d'identifiants (-C, défaut /etc/centreon/keycloak_credentials.conf) :
# Client à compte de service, rôles view-events et view-realm de
# realm-management, et portée kc-admin-api à partir de Keycloak 26.8 :
#   KEYCLOAK_CLIENT="..."
#   KEYCLOAK_SECRET="..."
# Royaume du client s'il diffère de -r :
#   KEYCLOAK_ROYAUME_CLIENT="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_keycloak_connexions.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_keycloak_connexions.sh $HOSTADDRESS$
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
royaume="master"
minutes=15
seuil_warning=10
seuil_critical=50
chemin=""
fichier_creds="/etc/centreon/keycloak_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Keycloak connexions (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -r  Royaume à surveiller (défaut master)
  -m  Période examinée, en minutes (défaut 15)
  -w  Échecs d'un même compte ou d'une même adresse avant WARNING (défaut 10)
  -c  Échecs d'un même compte ou d'une même adresse avant CRITICAL (défaut 50)
  -b  Préfixe d'URL de Keycloak, par exemple /auth (vide par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/keycloak_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skr:m:w:c:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        r) royaume="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minutes seuil_warning seuil_critical delai; do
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
for variable in KEYCLOAK_CLIENT KEYCLOAK_SECRET; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Keycloak connexions ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), rôles du client à vérifier, et sa portée kc-admin-api à partir de Keycloak 26.8"; exit $UNKNOWN ;;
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

# La demande de jeton passe par l'entrée standard de curl, pas par ses arguments
encoder() { jq -rn --arg v "$1" '$v | @uri'; }
formulaire="grant_type=client_credentials&client_id=$(encoder "$KEYCLOAK_CLIENT")&client_secret=$(encoder "$KEYCLOAK_SECRET")"
base_url+="${chemin%/}"
appel_json "/realms/${KEYCLOAK_ROYAUME_CLIENT:-$royaume}/protocol/openid-connect/token" jeton "400 401" --data @- <<< "$formulaire"
jeton=$(jq -r '.access_token // empty' <<< "$jeton")
[[ -z "$jeton" ]] && { echo "UNKNOWN - ${prefixe} : client ${KEYCLOAK_CLIENT} refusé, identifiants à vérifier"; exit $UNKNOWN; }
entete_curl "Authorization: Bearer ${jeton}"

appel_json "/admin/realms/${royaume}" description
[[ "$(jq -r '.eventsEnabled' <<< "$description")" == "true" ]] || { echo "UNKNOWN - ${prefixe} : enregistrement des événements désactivé dans le royaume ${royaume}"; exit $UNKNOWN; }
protection=""
[[ "$(jq -r '.bruteForceProtected' <<< "$description")" == "true" ]] || protection=", protection contre la force brute désactivée"

depuis=$(( ($(date +%s) - ${minutes%.*} * 60) * 1000 ))
# dateFrom n'accepte qu'un jour : le tri fin se fait ici
appel_json "/admin/realms/${royaume}/events?type=LOGIN_ERROR&max=2000&dateFrom=$(date -u -d "@$((depuis / 1000))" +%F)" evenements
total=$(jq --argjson d "$depuis" '[.[] | select(.time >= $d)] | length' <<< "$evenements")
pire=0
while IFS="$SEP" read -r genre nom nombre; do
    [[ -z "$genre" ]] && continue
    (( nombre > pire )) && pire=$nombre
    comparer "$nombre" "$seuil_warning" "$seuil_critical" "${genre} ${nom} : ${nombre} échecs en ${minutes} min"
done < <(jq -r --argjson d "$depuis" '[.[] | select(.time >= $d)]
    | ([.[] | {g: "compte", n: (.details.username // "inconnu")}], [.[] | {g: "adresse", n: (.ipAddress // "inconnue")}])
    | group_by(.n)[] | [.[0].g, .[0].n[0:60], (length | tostring)] | join("\u001f")' <<< "$evenements")
mesure echecs "$total"
mesure echecs_concentres "$pire" "" "$seuil_warning" "$seuil_critical"
conclure "${total} échec(s) en ${minutes} min dans ${royaume}, au plus ${pire} pour un même compte ou une même adresse${protection}"
