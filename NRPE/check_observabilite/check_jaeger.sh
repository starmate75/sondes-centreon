#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jaeger.sh
# Description : Supervise un serveur de traces Jaeger : service de requête,
#               services qui émettent des traces, et silence des services
#               attendus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_jaeger.sh <ip> [-p <n>] [-S] [-k] [-s <valeur>]
#               [-a <n>] [-b <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La sonde interroge l'API v3 (Jaeger 1.4x et 2.x), la même que l'interface web
# : une réponse prouve que le stockage derrière Jaeger est lisible. Avec -s,
# elle vérifie aussi que chaque application citée envoie encore des traces ;
# une instrumentation cassée par une mise à jour ne se voit sinon que le jour
# où l'on cherche une trace.
#
# Contrôles :
#   - injoignable, ou stockage illisible → CRITICAL
#   - aucun service connu → WARNING
#   - service attendu (-s) absent, ou sans trace depuis -a minutes → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jaeger.sh 192.0.2.10
#
#   Exiger des traces récentes de deux applications :
#   ./check_jaeger.sh 192.0.2.10 -s boutique,paiement -a 30
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jaeger.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=16686
https=0
insecure=0
services_attendus=""
age=60
chemin=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Jaeger (premier argument)
  -p  Port (défaut 16686)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -s  Services qui doivent avoir émis une trace récemment, séparés par des
      virgules
  -a  Ancienneté maximale de la dernière trace d'un service attendu, en minutes
      (défaut 60)
  -b  Préfixe d'URL de Jaeger, par exemple /jaeger (vide par défaut)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sks:a:b:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        s) services_attendus="$OPTARG" ;;
        a) age="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Jaeger ${hote}"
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

base_url+="${chemin%/}"
appel_json "/api/v3/services" reponse
jq -e '.services | type == "array"' <<< "$reponse" >/dev/null 2>&1 || reponse='{"services":[]}'
total=$(jq '.services | length' <<< "$reponse")
(( total == 0 )) && signaler $WARNING "aucun service n'a émis de trace"

maintenant=$(date +%s)
IFS=',' read -r -a attendus <<< "$services_attendus"
for service in "${attendus[@]}"; do
    if ! jq -e --arg s "$service" '.services | index($s)' <<< "$reponse" >/dev/null; then
        signaler $CRITICAL "service ${service} inconnu de Jaeger"
        continue
    fi
    # 404 : aucune trace dans l'intervalle demandé
    appel "/api/v3/traces" traces "404" -G --data-urlencode "query.service_name=${service}" \
        --data-urlencode "query.start_time_min=$(date -u -d "@$((maintenant - ${age%.*} * 60))" +%FT%TZ)" \
        --data-urlencode "query.start_time_max=$(date -u -d "@$((maintenant + 60))" +%FT%TZ)" \
        --data-urlencode "query.num_traces=1" --data-urlencode "query.search_depth=1"
    [[ "$traces" == *'"spanId"'* || "$traces" == *'"span_id"'* ]] || signaler $CRITICAL "service ${service} : aucune trace depuis ${age} min"
done
mesure services "$total"
conclure "${total} service(s) connu(s)${services_attendus:+, traces récentes pour ${services_attendus//,/, }}"
