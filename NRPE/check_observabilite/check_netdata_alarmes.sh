#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_netdata_alarmes.sh
# Description : Remonte dans Centreon les alarmes levées par un agent Netdata,
#               et vérifie que les machines qui lui sont rattachées envoient
#               encore leurs données
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_netdata_alarmes.sh <ip> [-p <n>] [-S] [-k]
#               [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Netdata applique ses propres règles à la seconde près : la sonde reprend son
# verdict au lieu de refaire les calculs. Sur un agent parent, elle contrôle
# aussi que chaque machine recopiée est encore joignable, faute de quoi ses
# alarmes resteraient figées.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - alarme CRITICAL ou WARNING de Netdata → même niveau, avec sa valeur ;
#     alarmes en silence ignorées
#   - machine recopiée injoignable → WARNING
#   - moteur d'alarmes désactivé → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/netdata_credentials.conf ;
# facultatif) :
# Jeton d'API, si l'accès direct est protégé :
#   NETDATA_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_netdata_alarmes.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_netdata_alarmes.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=19999
https=0
insecure=0
exclusion=""
fichier_creds="/etc/centreon/netdata_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Netdata (premier argument)
  -p  Port (défaut 19999)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -x  Expression régulière des alarmes à ignorer, sur leur nom ou leur
      graphique
  -C  Fichier d'identifiants (défaut /etc/centreon/netdata_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skx:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port delai; do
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

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Netdata ${hote}"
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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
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

[[ -n "${NETDATA_TOKEN:-}" ]] && entete_curl "Authorization: Bearer ${NETDATA_TOKEN}"

appel_json "/api/v1/info" infos
version=$(jq -r '.version // "?"' <<< "$infos")
appel_json "/api/v1/alarms" reponse
[[ "$(jq -r '.status' <<< "$reponse")" == "true" ]] || { echo "UNKNOWN - ${prefixe} : moteur d'alarmes désactivé"; exit $UNKNOWN; }
critiques=0; avertissements=0
while IFS="$SEP" read -r nom graphique statut valeur resume; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" ]] && [[ "$nom" =~ $exclusion || "$graphique" =~ $exclusion ]] && continue
    if [[ "$statut" == "CRITICAL" ]]; then
        critiques=$((critiques + 1)); niveau=$CRITICAL
    else
        avertissements=$((avertissements + 1)); niveau=$WARNING
    fi
    signaler "$niveau" "${resume:-$nom} (${graphique}) : ${valeur}"
done < <(jq -r '[.alarms[] | select((.status == "CRITICAL" or .status == "WARNING") and .silenced != true)] | sort_by(.status)[]
    | [.name, .chart[0:50], .status, .value_string, (.summary // "")] | map(tostring) | join("\u001f")' <<< "$reponse")
machines=$(jq '.mirrored_hosts_status // [] | length' <<< "$infos")
while read -r nom; do
    [[ -n "$nom" ]] && signaler $WARNING "machine ${nom} n'envoie plus ses données"
done < <(jq -r '.mirrored_hosts_status // [] | .[] | select(.reachable == false) | .hostname' <<< "$infos")
total=$(jq '.alarms | (.normal // 0) + (.warning // 0) + (.critical // 0)' <<< "$infos")
mesure alarmes_critiques "$critiques" "" "" 1
mesure alarmes_avertissement "$avertissements" "" 1
mesure machines "$machines"
conclure "version ${version}, ${total} alarme(s) évaluée(s) sans anomalie, ${machines} machine(s) suivie(s)"
