#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cloudflare_tunnels.sh
# Description : Surveille les tunnels Cloudflare (cloudflared) : tunnel tombé,
#               dégradé, ou porté par trop peu de connecteurs
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cloudflare_tunnels.sh <compte> [-u <valeur>]
#               [-x <valeur>] [-f <valeur>] [-E <valeur>] [-m <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un tunnel tombé coupe tous les services publiés derrière lui, avec une erreur
# 1033 pour les visiteurs. Vu du serveur, le processus cloudflared peut très
# bien tourner encore.
#
# Un tunnel jamais connecté (« inactive ») est ignoré, sauf s'il est désigné
# par -f.
#
# Contrôles :
#   - tunnel tombé (down) → CRITICAL ; dégradé, moins de quatre connexions →
#     WARNING
#   - moins de -m connecteurs distincts (facultatif) → WARNING
#   - tunnel demandé par -f et jamais connecté → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/cloudflare_credentials.conf)
# :
# Jeton d'API ; autorisation Compte > Cloudflare Tunnel > Lecture :
#   CLOUDFLARE_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_cloudflare_tunnels.sh 0123456789abcdef0123456789abcdef
#
#   Deux serveurs doivent porter le tunnel :
#   ./check_cloudflare_tunnels.sh 0123456789abcdef0123456789abcdef -f '^production$' -m 2
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_cloudflare_tunnels.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://api.cloudflare.com"
relais=""
filtre=""
exclusion=""
connecteurs=""
fichier_creds="/etc/centreon/cloudflare_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <compte> [options]

  <compte>  Identifiant du compte Cloudflare, 32 caractères (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.cloudflare.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -f  Expression régulière des tunnels suivis (défaut : tous)
  -E  Expression régulière des tunnels à ignorer
  -m  Nombre minimal de connecteurs par tunnel avant WARNING (facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/cloudflare_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:f:E:m:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        m) connecteurs="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Identifiant du compte Cloudflare : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<compte> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in connecteurs delai; do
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
[[ -n "${CLOUDFLARE_JETON:-}" ]] || { echo "UNKNOWN - CLOUDFLARE_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Tunnels Cloudflare ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonctions jq : date ISO en secondes, puis âge de cette date. jq 1.6 se décale d'une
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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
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

entete_curl "Authorization: Bearer ${CLOUDFLARE_JETON}"

[[ "$hote" =~ ^[0-9a-f]{32}$ ]] || { echo "UNKNOWN - Identifiant de compte invalide : ${hote}"; exit $UNKNOWN; }
prefixe="Tunnels Cloudflare"
total=0; page=1; pages=1; jamais=0
while (( page <= pages )); do
    appel_json "/client/v4/accounts/${hote}/cfd_tunnel?is_deleted=false&per_page=100&page=${page}" reponse
    pages=$(jq -r '(.result_info | if .total_pages then .total_pages elif (.total_count // 0) > 100 then (.total_count / 100 | ceil) else 1 end) // 1' <<< "$reponse")
    while IFS="$SEP" read -r nom statut depuis clients; do
        [[ -z "$nom" ]] && continue
        [[ -n "$filtre" && ! "$nom" =~ $filtre ]] && continue
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        case $statut in
            healthy) ;;
            down) signaler $CRITICAL "${nom} tombé${depuis:+ depuis $(duree "$depuis")}" ;;
            inactive) [[ -z "$filtre" ]] && { jamais=$((jamais + 1)); continue; }; signaler $CRITICAL "${nom} jamais connecté" ;;
            *) signaler $WARNING "${nom} dégradé" ;;
        esac
        total=$((total + 1))
        [[ -n "$connecteurs" && "$statut" != "down" && "$statut" != "inactive" ]] && (( clients < ${connecteurs%.*} )) && signaler $WARNING "${nom} : ${clients} connecteur(s) (minimum ${connecteurs})"
    done < <(jq -r "$DATES"'.result[] | [.name, .status, (if .conns_inactive_at then (.conns_inactive_at | age) else "" end), ([.connections[]?.client_id] | unique | length)] | map(tostring) | join("\u001f")' <<< "$reponse")
    wait $! || lecture_ratee
    page=$((page + 1))
done
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun tunnel${filtre:+ ne correspond à ${filtre}}"; exit $UNKNOWN; }
mesure tunnels "$total"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${total} tunnel(s) en service$( (( jamais > 0 )) && echo ", ${jamais} jamais connecté(s)")"
