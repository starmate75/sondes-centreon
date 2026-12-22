#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rundeck_travaux.sh
# Description : Contrôle les travaux Rundeck de tous les projets : dernière
#               exécution en échec, ou exécution qui n'en finit pas
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rundeck_travaux.sh <ip> [-p <n>] [-S] [-k]
#               [-P <valeur>] [-x <valeur>] [-j <n>] [-m <n>] [-b <valeur>]
#               [-v <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La sonde retient la dernière exécution terminée de chaque travail : un échec
# suivi d'une réussite n'est plus une panne. Les commandes lancées à la main
# hors d'un travail sont ignorées.
#
# Contrôles :
#   - dernière exécution en échec ou hors délai → CRITICAL ; interrompue à la
#     main → sans alerte
#   - exécution en cours depuis plus de -m minutes (défaut 360) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/rundeck_credentials.conf) :
# Jeton d'API, lecture des projets et des exécutions :
#   RUNDECK_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rundeck_travaux.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rundeck_travaux.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=4440
https=0
insecure=0
projets=""
exclusion=""
jours=7
minutes=360
chemin=""
version_api=41
fichier_creds="/etc/centreon/rundeck_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Rundeck travaux (premier argument)
  -p  Port (défaut 4440)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -P  Projets à contrôler, séparés par des virgules (tous par défaut)
  -x  Expression régulière des travaux à ignorer, sous la forme
      projet/groupe/nom
  -j  Période examinée, en jours (défaut 7)
  -m  Durée d'une exécution en cours avant WARNING, en minutes (défaut 360)
  -b  Préfixe d'URL de Rundeck, par exemple /rundeck (vide par défaut)
  -v  Version de l'API à utiliser (défaut 41, soit Rundeck 4 et plus)
  -C  Fichier d'identifiants (défaut /etc/centreon/rundeck_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkP:x:j:m:b:v:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        P) projets="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        v) version_api="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours minutes version_api delai; do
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
[[ -n "${RUNDECK_TOKEN:-}" ]] || { echo "UNKNOWN - RUNDECK_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Rundeck travaux ${hote}"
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

entete_curl "X-Rundeck-Auth-Token: ${RUNDECK_TOKEN}"
options_curl+=(-H 'Accept: application/json')

base_url+="${chemin%/}"
racine="/api/${version_api%.*}"
maintenant=$(date +%s)
if [[ -n "$projets" ]]; then
    liste=$(tr ',' '\n' <<< "$projets")
else
    appel_json "${racine}/projects" reponse
    liste=$(jq -r '.[].name' <<< "$reponse")
fi
[[ -z "$liste" ]] && { echo "UNKNOWN - ${prefixe} : aucun projet visible avec ce jeton"; exit $UNKNOWN; }
total=0; en_echec=0; en_cours=0
while read -r projet; do
    [[ -z "$projet" ]] && continue
    appel_json "${racine}/project/${projet// /%20}/executions?recentFilter=${jours%.*}d&max=500" executions
    while IFS="$SEP" read -r nom statut quand; do
        [[ -z "$nom" ]] && continue
        nom="${projet}/${nom}"
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        total=$((total + 1))
        case $statut in
            failed|timedout|failed-with-retry) en_echec=$((en_echec + 1)); signaler $CRITICAL "${nom} en échec il y a $(duree $((maintenant - quand / 1000)))" ;;
        esac
    done < <(jq -r '[.executions[] | select(.job != null and .status != "running" and .status != "scheduled")] | group_by(.job.id)[] | max_by(.id)
        | [((.job.group // "" | if . == "" then "" else . + "/" end) + .job.name), .status, (."date-ended".unixtime // ."date-started".unixtime | tostring)] | join("\u001f")' <<< "$executions")
    appel_json "${racine}/project/${projet// /%20}/executions/running?max=200" executions
    while IFS="$SEP" read -r nom quand; do
        [[ -z "$nom" ]] && continue
        [[ -n "$exclusion" && "${projet}/${nom}" =~ $exclusion ]] && continue
        en_cours=$((en_cours + 1))
        age=$((maintenant - quand / 1000))
        (( age > ${minutes%.*} * 60 )) && signaler $WARNING "${projet}/${nom} en cours depuis $(duree "$age")"
    done < <(jq -r '.executions[] | select(.job != null) | [((.job.group // "" | if . == "" then "" else . + "/" end) + .job.name), (."date-started".unixtime | tostring)] | join("\u001f")' <<< "$executions")
done <<< "$liste"
mesure travaux "$total"
mesure travaux_en_echec "$en_echec" "" "" 1
mesure travaux_en_cours "$en_cours"
conclure "${total} travail(aux) exécuté(s) en ${jours} jour(s) et aucun resté en échec, ${en_cours} en cours"
