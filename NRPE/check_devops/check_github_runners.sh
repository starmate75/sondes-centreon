#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_github_runners.sh
# Description : Contrôle les runners auto-hébergés GitHub Actions d'une
#               organisation ou d'un dépôt : hors ligne, ou tous occupés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_github_runners.sh <propriétaire> [-U <valeur>] [-n <n>]
#               [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un travail qui réclame un runner auto-hébergé absent attend vingt-quatre
# heures avant d'échouer. GitHub retire aussi de la liste un runner resté
# quatorze jours sans contact : le nombre attendu (-n) couvre ce cas.
#
# Contrôles :
#   - moins de -n runners en ligne (défaut 1) → CRITICAL
#   - runner hors ligne → WARNING
#   - tous les runners en ligne occupés → signalé dans le texte et la métrique,
#     sans alerte
#
# Fichier d'identifiants (-C, défaut /etc/centreon/github_credentials.conf) :
# Organisation : droit Self-hosted runners en lecture ; dépôt : droit
# Administration en lecture :
#   GITHUB_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_github_runners.sh exemple/projet
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_github_runners.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://api.github.com"
minimum=1
exclusion=""
fichier_creds="/etc/centreon/github_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <propriétaire> [options]

  <propriétaire>  Organisation, ou dépôt sous la forme propriétaire/nom
        (premier argument)
  -U  Adresse de l'API (défaut https://api.github.com)
  -n  Nombre minimal de runners en ligne (défaut 1)
  -x  Expression régulière des runners à ignorer, sur leur nom
  -C  Fichier d'identifiants (défaut /etc/centreon/github_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "U:n:x:C:t:h" opt; do
    case $opt in
        U) url="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Propriétaire manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (le propriétaire doit être le premier argument)"; exit $UNKNOWN; }
for nombre in minimum delai; do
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
[[ -n "${GITHUB_TOKEN:-}" ]] || { echo "UNKNOWN - GITHUB_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="GitHub runners ${hote}"
options_curl=()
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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), jeton à vérifier ou quota de l'API épuisé"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, propriétaire introuvable, ou invisible avec ce jeton"; exit $UNKNOWN ;;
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

entete_curl "Authorization: Bearer ${GITHUB_TOKEN}"
options_curl+=(-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')

racine="/orgs/${hote}"
[[ "$hote" == */* ]] && racine="/repos/${hote}"
total=0; en_ligne=0; occupes=0; page=1
while (( page <= 10 )); do
    appel_json "${racine}/actions/runners?per_page=100&page=${page}" reponse
    while IFS="$SEP" read -r nom statut occupe; do
        [[ -z "$nom" ]] && continue
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        total=$((total + 1))
        if [[ "$statut" == "online" ]]; then
            en_ligne=$((en_ligne + 1))
            [[ "$occupe" == "true" ]] && occupes=$((occupes + 1))
        else
            signaler $WARNING "runner ${nom} hors ligne"
        fi
    done < <(jq -r '.runners[] | [.name, .status, .busy] | map(tostring) | join("\u001f")' <<< "$reponse")
    (( $(jq '.runners | length' <<< "$reponse") < 100 )) && break
    page=$((page + 1))
done
(( en_ligne < ${minimum%.*} )) && signaler $CRITICAL "${en_ligne} runner(s) en ligne sur ${total}, ${minimum} attendu(s) au moins"
mesure runners_en_ligne "$en_ligne"
mesure runners_hors_ligne "$((total - en_ligne))" "" 1
mesure runners_occupes "$occupes"
conclure "${en_ligne} runner(s) en ligne, ${occupes} occupé(s)"
