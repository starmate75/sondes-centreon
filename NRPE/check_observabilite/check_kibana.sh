#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kibana.sh
# Description : Supervise un serveur Kibana par /api/status : état global,
#               liaison avec Elasticsearch, greffons dégradés et occupation de
#               la mémoire Node.js
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kibana.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Kibana distingue quatre niveaux : available, degraded, unavailable, critical.
# Sans authentification sur un cluster sécurisé, il ne donne que l'état global
# ; avec un compte, la sonde nomme aussi les greffons touchés et lit la
# mémoire.
#
# Contrôles :
#   - injoignable, état unavailable ou critical → CRITICAL ; état degraded →
#     WARNING
#   - liaison avec Elasticsearch ou objets enregistrés indisponibles → CRITICAL
#   - tas Node.js ≥ -w / -c % de sa limite (défaut 80 / 95)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/kibana_credentials.conf ;
# facultatif) :
# Clé d'API Elasticsearch, forme encodée :
#   KIBANA_API_KEY="..."
#   KIBANA_USER="..."
#   KIBANA_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_kibana.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_kibana.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5601
https=0
insecure=0
tas_warning=80
tas_critical=95
fichier_creds="/etc/centreon/kibana_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Kibana (premier argument)
  -p  Port (défaut 5601)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Occupation du tas Node.js avant WARNING, en % de sa limite (défaut 80)
  -c  Occupation du tas Node.js avant CRITICAL, en % de sa limite (défaut 95)
  -C  Fichier d'identifiants (défaut /etc/centreon/kibana_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) tas_warning="$OPTARG" ;;
        c) tas_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port tas_warning tas_critical delai; do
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
prefixe="Kibana ${hote}"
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

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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

if [[ -n "${KIBANA_API_KEY:-}" ]]; then
    entete_curl "Authorization: ApiKey ${KIBANA_API_KEY}"
elif [[ -n "${KIBANA_USER:-}" ]]; then
    compte_curl "$KIBANA_USER" "${KIBANA_PASS:-}"
fi

appel_json "/api/status" reponse "503"
niveau=$(jq -r '.status.overall.level // .status.overall.state // empty' <<< "$reponse")
[[ -z "$niveau" ]] && { echo "UNKNOWN - ${prefixe} : état absent de /api/status"; exit $UNKNOWN; }
version=$(jq -r '.version.number // empty' <<< "$reponse")
resume=$(jq -r '.status.overall.summary // "sans détail"' <<< "$reponse" | cut -c1-140)
case $niveau in
    available|green) ;;
    degraded|yellow) signaler $WARNING "état ${niveau} : ${resume}" ;;
    *) signaler $CRITICAL "état ${niveau} : ${resume}" ;;
esac
while IFS="$SEP" read -r genre nom etat_element texte; do
    [[ -z "$genre" ]] && continue
    severite=$WARNING
    [[ "$genre" == "service" && "$etat_element" != "degraded" ]] && severite=$CRITICAL
    signaler "$severite" "${genre} ${nom} ${etat_element} : ${texte}"
done < <(jq -r '((.status.core // {} | to_entries[] | ["service", .key, .value]),
                 (.status.plugins // {} | to_entries[] | ["greffon", .key, .value]))
    | select(.[2].level != "available") | [.[0], .[1], .[2].level, (.[2].summary // "" | .[0:100] | gsub("\n"; " "))]
    | join("\u001f")' <<< "$reponse")

IFS="$SEP" read -r utilise limite < <(jq -r '[.metrics.process.memory.heap.used_in_bytes // "", .metrics.process.memory.heap.size_limit // ""] | map(tostring) | join("\u001f")' <<< "$reponse")
texte_tas=""
if [[ -n "$limite" && "$limite" != "0" ]]; then
    taux=$((utilise * 100 / limite))
    comparer "$taux" "$tas_warning" "$tas_critical" "tas Node.js à ${taux} %"
    mesure tas "$taux" % "$tas_warning" "$tas_critical"
    texte_tas=", tas à ${taux} %"
fi
conclure "${version:+version ${version}, }état ${niveau}${texte_tas}"
