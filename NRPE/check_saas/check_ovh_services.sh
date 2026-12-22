#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ovh_services.sh
# Description : Prévient avant l'expiration des services d'un compte OVHcloud :
#               domaines, hébergements, serveurs, messageries, renouvellement
#               automatique compris
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ovh_services.sh [-u <valeur>] [-x <valeur>] [-w <n>]
#               [-c <n>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un domaine sans renouvellement automatique, une carte bancaire expirée : le
# service est suspendu, puis supprimé avec ses données. Les courriels de rappel
# partent à l'adresse du compte, que personne ne lit forcément.
#
# Compter un quart de seconde par service : au-delà de cent cinquante, répartir
# avec -E sur plusieurs clés.
#
# Contrôles :
#   - service sans renouvellement automatique expirant sous -w / -c jours
#     (défaut 30 / 7)
#   - service expiré ou suspendu → CRITICAL
#   - service résilié, dont la fin est voulue → compté
#   - service sans renouvellement propre, rattaché à un autre → échéance non
#     jugée
#
# Fichier d'identifiants (-C, défaut /etc/centreon/ovh_credentials.conf) :
# Clé d'application, créée sur https://eu.api.ovh.com/createToken/ :
#   OVH_APPLICATION="xxxxxxxxxxxx"
# Secret de l'application :
#   OVH_SECRET="xxxxxxxxxxxx"
# Clé de consommateur, limitée à GET /services et GET /services/* :
#   OVH_CONSOMMATEUR="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sans les services de test :
#   ./check_ovh_services.sh -E '^test-' -w 45
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_ovh_services.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://eu.api.ovh.com"
relais=""
jours_warning=30
jours_critical=7
exclusion=""
fichier_creds="/etc/centreon/ovh_credentials.conf"
delai=15
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut https://eu.api.ovh.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Jours restants avant WARNING, sans renouvellement automatique (défaut 30)
  -c  Jours restants avant CRITICAL, sans renouvellement automatique (défaut 7)
  -E  Expression régulière des services à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/ovh_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 15)
AIDE
}

while getopts "u:x:w:c:E:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours_warning jours_critical delai; do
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
for variable in OVH_APPLICATION OVH_SECRET OVH_CONSOMMATEUR; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Services OVH"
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

# Écrit les en-têtes signés d'une lecture : la signature dépend de la route et de l'heure
signer() {
    local horodatage signature
    horodatage=$(($(date +%s) + decalage))
    signature=$(printf '%s' "${OVH_SECRET}+${OVH_CONSOMMATEUR}+GET+${base_url}$1++${horodatage}" | sha1sum)
    : > "$config_curl"
    entete_curl "X-Ovh-Application: ${OVH_APPLICATION}"
    entete_curl "X-Ovh-Consumer: ${OVH_CONSOMMATEUR}"
    entete_curl "X-Ovh-Timestamp: ${horodatage}"
    entete_curl "X-Ovh-Signature: \$1\$${signature%% *}"
}
decalage=0
appel /1.0/auth/time heure_ovh
[[ "$heure_ovh" =~ ^[0-9]+$ ]] || lecture_ratee
# Une horloge décalée de quelques secondes suffit à faire refuser la signature
decalage=$((heure_ovh - $(date +%s)))
signer /1.0/services
appel_json /1.0/services numeros
total=0; resilies=0; minimum=""
while read -r numero; do
    [[ -z "$numero" ]] && continue
    signer "/1.0/services/${numero}"
    appel_json "/1.0/services/${numero}" fiche 404
    [[ "$code_http" == "404" ]] && continue
    IFS="$SEP" read -r nom statut mode fin reste < <(jq -r "$DATES"'[((.resource.displayName // .resource.name // "?") + (if .route.path then " (" + (.route.path | split("/")[1:3] | map(select(startswith("{") | not)) | join(" ")) + ")" else "" end)),
        (.billing.lifecycle.current.state // .resource.state // ""), (.billing.renew.current.mode // ""), ((.billing.lifecycle.current.pendingActions // []) | join(",")),
        (if .billing.expirationDate then (-(.billing.expirationDate | age) / 86400 | floor) else "" end)] | map(tostring) | join("\u001f")' <<< "$fiche")
    wait $! || lecture_ratee
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$fin" == *terminate* ]]; then resilies=$((resilies + 1)); continue; fi
    case ${statut,,} in
        active|toactivate|ok|"") ;;
        *suspended*|*expired*|*unpaid*|*terminated*|*blocked*) signaler $CRITICAL "${nom} : ${statut}"; continue ;;
        *) signaler $WARNING "${nom} : ${statut}" ;;
    esac
    # Sans mode de renouvellement, le service suit un autre (messagerie d'un domaine) : sa date ne compte pas
    [[ -z "$reste" || -z "$mode" ]] && continue
    if (( reste < 0 )); then signaler $CRITICAL "${nom} expiré depuis $((-reste)) j"; continue; fi
    [[ "$mode" == "automatic" ]] && continue
    [[ -z "$minimum" ]] && minimum=$reste
    (( reste < minimum )) && minimum=$reste
    if (( reste < ${jours_critical%.*} )); then signaler $CRITICAL "${nom} expire dans ${reste} j, sans renouvellement automatique"
    elif (( reste < ${jours_warning%.*} )); then signaler $WARNING "${nom} expire dans ${reste} j, sans renouvellement automatique"; fi
done < <(jq -r '.[]' <<< "$numeros")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun service visible avec cette clé"; exit $UNKNOWN; }
mesure services "$total"
mesure services_resilies "$resilies"
[[ -n "$minimum" ]] && perfdata+="'jours_restants_minimum'=${minimum};${jours_warning}:;${jours_critical}: "
conclure "${total} service(s)${minimum:+, prochaine échéance manuelle dans ${minimum} j}$( (( resilies > 0 )) && echo ", ${resilies} résilié(s)")"
