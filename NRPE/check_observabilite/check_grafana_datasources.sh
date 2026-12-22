#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_grafana_datasources.sh
# Description : Teste chaque source de données déclarée dans Grafana, comme le
#               fait le bouton « Save & test », et signale celles qui ne
#               répondent plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_grafana_datasources.sh <ip> [-p <n>] [-S] [-k]
#               [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une source de données en panne (mot de passe changé, certificat expiré,
# serveur déplacé) laisse des tableaux de bord vides, et ses règles d'alerte
# cessent d'évaluer quoi que ce soit. Grafana lui-même reste parfaitement
# disponible.
#
# Contrôles :
#   - source testée en échec → CRITICAL, avec le message renvoyé
#   - source dont le greffon ne sait pas se tester → comptée à part, sans
#     alerte
#   - aucune source déclarée ou visible avec ce compte → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/grafana_credentials.conf ;
# facultatif) :
# Jeton d'un compte de service, rôle Admin ou droit datasources:read :
#   GRAFANA_TOKEN="..."
#   GRAFANA_USER="..."
#   GRAFANA_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_grafana_datasources.sh 192.0.2.10
#
#   Ignorer les sources de recette :
#   ./check_grafana_datasources.sh 192.0.2.10 -x '^recette-'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_grafana_datasources.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=3000
https=0
insecure=0
exclusion=""
fichier_creds="/etc/centreon/grafana_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Grafana (premier argument)
  -p  Port (défaut 3000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -x  Expression régulière des sources à ignorer, sur leur nom
  -C  Fichier d'identifiants (défaut /etc/centreon/grafana_credentials.conf)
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
prefixe="Grafana ${hote}"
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

if [[ -n "${GRAFANA_TOKEN:-}" ]]; then
    entete_curl "Authorization: Bearer ${GRAFANA_TOKEN}"
elif [[ -n "${GRAFANA_USER:-}" ]]; then
    compte_curl "$GRAFANA_USER" "${GRAFANA_PASS:-}"
else
    echo "UNKNOWN - GRAFANA_TOKEN ou GRAFANA_USER absent de ${fichier_creds}"
    exit $UNKNOWN
fi

appel_json "/api/datasources" sources
total=0; saines=0; sans_test=0
while IFS="$SEP" read -r uid nom type; do
    [[ -z "$uid" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    # 400 et 500 portent le résultat du test ; 404 ou 501 : greffon sans test
    appel "/api/datasources/uid/${uid}/health" resultat "400 404 500 501 502 503"
    if [[ "$(jq -r '.status // empty' <<< "$resultat" 2>/dev/null)" == "OK" ]]; then
        saines=$((saines + 1))
    elif [[ "$code_http" == "404" || "$code_http" == "501" ]]; then
        sans_test=$((sans_test + 1))
    else
        message=$(jq -r '.message // "sans message"' <<< "$resultat" 2>/dev/null | cut -c1-140)
        signaler $CRITICAL "${nom} (${type}) : ${message:-HTTP ${code_http}}"
    fi
done < <(jq -r '.[] | [.uid, .name, .type] | map(tostring) | join("\u001f")' <<< "$sources")

(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune source de données visible avec ce compte"; exit $UNKNOWN; }
mesure sources "$total"
mesure sources_en_echec "$((total - saines - sans_test))" "" "" 1
conclure "${saines}/${total} source(s) de données en ligne$( (( sans_test > 0 )) && echo ", ${sans_test} sans test possible")"
