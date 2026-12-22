#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_airflow.sh
# Description : Supervise un serveur Apache Airflow 2 ou 3 : base de
#               métadonnées, battement de l'ordonnanceur, du déclencheur et de
#               l'analyseur de DAG
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_airflow.sh <ip> [-p <n>] [-S] [-k] [-a <n>]
#               [-b <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'interface web d'Airflow est un processus à part : elle s'affiche très bien
# avec un ordonnanceur mort, et les DAG semblent simplement attendre leur
# heure. L'état publié par Airflow, sans authentification, donne la date du
# dernier battement de chaque composant.
#
# Contrôles :
#   - injoignable, ou base de métadonnées en échec → CRITICAL
#   - ordonnanceur en panne ou battement plus vieux que -a secondes (défaut 60)
#     → CRITICAL
#   - déclencheur ou analyseur de DAG en panne → WARNING ; composant pas
#     déployé → ignoré
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_airflow.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_airflow.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8080
https=0
insecure=0
age_maximal=60
chemin=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Airflow (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -a  Âge maximal d'un battement, en secondes (défaut 60)
  -b  Préfixe d'URL d'Airflow, par exemple /airflow (vide par défaut)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ska:b:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        a) age_maximal="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age_maximal delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Airflow ${hote}"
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

base_url+="${chemin%/}"
# Airflow 3 a déplacé la route ; Airflow 2 répond 404 à la nouvelle
appel "/api/v2/monitor/health" sante "404 405"
[[ "$code_http" != "200" ]] && appel_json "/health" sante
jq -e '.metadatabase' <<< "$sante" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : état des composants absent de la réponse"; exit $UNKNOWN; }
maintenant=$(date +%s)
[[ "$(jq -r '.metadatabase.status' <<< "$sante")" != "healthy" ]] && signaler $CRITICAL "base de métadonnées en échec"
texte=""
while IFS="$SEP" read -r cle nom gravite statut battement; do
    if [[ -z "$statut" ]]; then
        [[ "$cle" == "scheduler" ]] && signaler $CRITICAL "ordonnanceur jamais vu"
        continue
    fi
    age=0
    [[ -n "$battement" ]] && age=$((maintenant - $(date -d "$battement" +%s)))
    (( age < 0 )) && age=0
    if [[ "$statut" != "healthy" ]] || (( age > ${age_maximal%.*} )); then
        signaler "$gravite" "${nom} ${statut}, dernier battement il y a $(duree "$age")"
    fi
    mesure "battement_${cle}" "$age" s "" "$age_maximal"
    texte+=", ${nom} (${age} s)"
done < <(jq -r --arg w "$WARNING" --arg c "$CRITICAL" '
    [["scheduler", "ordonnanceur", $c], ["triggerer", "déclencheur", $w], ["dag_processor", "analyseur de DAG", $w]][] as $e
    | .[$e[0]] as $v | $e + [($v.status // ""), ($v["latest_\($e[0])_heartbeat"] // "")] | join("\u001f")' <<< "$sante")
conclure "base en ligne${texte}"
