#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_github_workflows.sh
# Description : Contrôle les workflows GitHub Actions d'un dépôt : dernière
#               exécution en échec sur la branche par défaut, ou workflow
#               désactivé par GitHub
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_github_workflows.sh <dépôt> [-U <valeur>] [-b <valeur>]
#               [-i <valeur>] [-x <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# GitHub désactive de lui-même les workflows planifiés d'un dépôt public resté
# soixante jours sans activité : la sauvegarde ou la vérification nocturne
# s'arrête, sans échec. La sonde regarde l'état de chaque workflow en plus de
# sa dernière exécution.
#
# Sans jeton, GitHub accepte 60 appels par heure et par adresse : la sonde en
# fait trois, soit un contrôle toutes les dix minutes au mieux pour deux ou
# trois dépôts.
#
# Contrôles :
#   - dernière exécution terminée d'un workflow en échec, ou hors délai →
#     CRITICAL
#   - workflow désactivé pour inactivité → WARNING ; désactivé à la main →
#     ignoré
#   - dépôt introuvable ou invisible avec ce jeton → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/github_credentials.conf ;
# facultatif) :
# Jeton à granularité fine, droit Actions en lecture ; inutile pour un dépôt
# public :
#   GITHUB_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_github_workflows.sh exemple/projet
#
#   Un seul workflow, sur GitHub Enterprise :
#   ./check_github_workflows.sh exemple/projet -U https://github.exemple.fr/api/v3 -i '^Déploiement$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_github_workflows.sh $ARG1$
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
branche=""
inclusion=""
exclusion=""
fichier_creds="/etc/centreon/github_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <dépôt> [options]

  <dépôt>  Dépôt sous la forme propriétaire/nom (premier argument)
  -U  Adresse de l'API (défaut https://api.github.com)
  -b  Branche à contrôler (celle par défaut du dépôt si absente)
  -i  Expression régulière des workflows à contrôler, sur leur nom (tous par
      défaut)
  -x  Expression régulière des workflows à ignorer, sur leur nom
  -C  Fichier d'identifiants (défaut /etc/centreon/github_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "U:b:i:x:C:t:h" opt; do
    case $opt in
        U) url="$OPTARG" ;;
        b) branche="$OPTARG" ;;
        i) inclusion="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Dépôt manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (le dépôt doit être le premier argument)"; exit $UNKNOWN; }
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

base_url="${url%/}"
prefixe="GitHub Actions ${hote}"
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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), jeton à vérifier ou quota de l'API épuisé (60 appels par heure sans jeton)"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, dépôt introuvable, ou invisible avec ce jeton"; exit $UNKNOWN ;;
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

[[ -n "${GITHUB_TOKEN:-}" ]] && entete_curl "Authorization: Bearer ${GITHUB_TOKEN}"
options_curl+=(-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')

[[ "$hote" == */* ]] || { echo "UNKNOWN - Dépôt attendu sous la forme propriétaire/nom : ${hote}"; exit $UNKNOWN; }
if [[ -z "$branche" ]]; then
    appel_json "/repos/${hote}" depot
    branche=$(jq -r '.default_branch' <<< "$depot")
fi
appel_json "/repos/${hote}/actions/workflows?per_page=100" workflows
appel_json "/repos/${hote}/actions/runs?per_page=100&exclude_pull_requests=true&branch=$(jq -rn --arg b "$branche" '$b | @uri')" executions
maintenant=$(date +%s)
total=0; en_echec=0; sans_execution=0
while IFS="$SEP" read -r nom statut numero conclusion quand; do
    [[ -z "$nom" ]] && continue
    [[ -n "$inclusion" && ! "$nom" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    [[ "$statut" == "disabled_manually" ]] && continue
    total=$((total + 1))
    if [[ "$statut" == "disabled_inactivity" ]]; then
        signaler $WARNING "${nom} désactivé par GitHub pour inactivité"
        continue
    fi
    case $conclusion in
        failure|timed_out|startup_failure) en_echec=$((en_echec + 1)); signaler $CRITICAL "${nom} n° ${numero} en échec il y a $(duree $((maintenant - $(date -d "$quand" +%s))))" ;;
        "") sans_execution=$((sans_execution + 1)) ;;
    esac
done < <(jq -r --slurpfile e <(printf '%s' "$executions") '
    ([$e[0].workflow_runs[] | select(.status == "completed" and .conclusion != "cancelled" and .conclusion != "skipped")]
      | group_by(.workflow_id) | map({key: (.[0].workflow_id | tostring), value: max_by(.run_number)}) | from_entries) as $derniers
    | .workflows[] | $derniers[.id | tostring] as $d
    | [.name, .state, ($d.run_number // ""), ($d.conclusion // ""), ($d.updated_at // "")] | map(tostring) | join("\u001f")' <<< "$workflows")
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun workflow actif correspondant"; exit $UNKNOWN; }
mesure workflows "$total"
mesure workflows_en_echec "$en_echec" "" "" 1
conclure "${total} workflow(s) sans échec sur ${branche}, dont ${sans_execution} sans exécution récente"
