#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_thanos.sh
# Description : Supervise un Thanos Query : disponibilité et état de chaque
#               source interrogée (sidecar, store, ruler, receive)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_thanos.sh <ip> [-p <n>] [-S] [-k] [-n <n>]
#               [-r <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Thanos Query répond avec ce qu'il a : une source injoignable donne un
# résultat partiel, avec un simple avertissement que Grafana masque souvent.
# Une source tombée disparaît même de la liste au bout de quelques minutes,
# d'où le nombre et les types attendus.
#
# Contrôles :
#   - injoignable ou pas prêt → CRITICAL
#   - source en erreur → CRITICAL, avec le message
#   - moins de -n sources, ou type exigé par -r absent → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_thanos.sh 192.0.2.10
#
#   Exiger au moins deux sidecars et un store :
#   ./check_thanos.sh 192.0.2.10 -n 3 -r sidecar,store
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_thanos.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=10902
https=0
insecure=0
minimum=1
types=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Thanos Query (premier argument)
  -p  Port (défaut 10902)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Nombre minimal de sources attendues (défaut 1)
  -r  Types de sources exigés, séparés par des virgules (exemple :
      sidecar,store)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:r:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) minimum="$OPTARG" ;;
        r) types="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Thanos Query ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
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

appel "/-/ready" pret "503"
[[ "$code_http" != "200" ]] && signaler $CRITICAL "pas prêt (${pret:0:120})"
appel_json "/api/v1/stores" reponse
jq -e '.data | type == "object"' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : liste des sources absente, interroger le composant query"; exit $UNKNOWN; }
total=$(jq '[.data[]? | .[]?] | length' <<< "$reponse")
en_erreur=0
while IFS="$SEP" read -r type nom erreur; do
    [[ -z "$type" ]] && continue
    en_erreur=$((en_erreur + 1))
    signaler $CRITICAL "${type} ${nom} : ${erreur}"
done < <(jq -r '.data | to_entries[] | .key as $t | .value[]? | select(.lastError != null)
    | [$t, .name, (.lastError | if type == "string" then . else tojson end | .[0:140])] | join("\u001f")' <<< "$reponse")
(( total < ${minimum%.*} )) && signaler $CRITICAL "${total} source(s), ${minimum} attendue(s) au moins"
IFS=',' read -r -a exiges <<< "$types"
for type in "${exiges[@]}"; do
    [[ "$(jq --arg t "$type" '.data[$t] // [] | length' <<< "$reponse")" == "0" ]] && signaler $CRITICAL "aucune source de type ${type}"
done
detail=$(jq -r '[.data | to_entries[] | select(.value | length > 0) | "\(.value | length) \(.key)"] | join(", ")' <<< "$reponse")
mesure sources "$total" "" "" ""
mesure sources_en_erreur "$en_erreur" "" "" 1
conclure "${total} source(s) en ligne (${detail})"
