#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_meilisearch.sh
# Description : Supervise un moteur de recherche Meilisearch : santé,
#               indexations en échec et file de tâches
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_meilisearch.sh <ip> [-p <n>] [-S] [-k] [-f <n>]
#               [-w <n>] [-c <n>] [-a <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Meilisearch accepte un document avant de l'indexer. Si l'indexation échoue
# ensuite, l'application a déjà reçu sa réponse positive : la recherche rend
# d'anciens résultats, sans la moindre erreur.
#
# Contrôles :
#   - injoignable, ou santé autre que « available » → CRITICAL
#   - tâche en échec sur -f minutes (défaut 60) → WARNING, avec le motif
#   - tâches en file ≥ -w / -c (défaut 100 / 1000)
#   - plus vieille tâche en file depuis ≥ -a secondes (défaut 900) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/meilisearch_credentials.conf
# ; facultatif) :
# Clé d'API avec les droits tasks.get et stats.get :
#   MEILI_CLE="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_meilisearch.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_meilisearch.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=7700
https=0
insecure=0
minutes=60
file_warning=100
file_critical=1000
attente=900
fichier_creds="/etc/centreon/meilisearch_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Meilisearch (premier argument)
  -p  Port (défaut 7700)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -f  Période d'observation des tâches en échec, en minutes (défaut 60)
  -w  Tâches en file avant WARNING (défaut 100)
  -c  Tâches en file avant CRITICAL (défaut 1000)
  -a  Attente de la plus vieille tâche avant WARNING, en secondes (défaut 900)
  -C  Fichier d'identifiants (défaut
      /etc/centreon/meilisearch_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skf:w:c:a:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        f) minutes="$OPTARG" ;;
        w) file_warning="$OPTARG" ;;
        c) file_critical="$OPTARG" ;;
        a) attente="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minutes file_warning file_critical attente delai; do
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
prefixe="Meilisearch ${hote}"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

[[ -n "${MEILI_CLE:-}" ]] && entete_curl "Authorization: Bearer ${MEILI_CLE}"

appel_json "/health" sante
[[ "$(jq -r '.status // empty' <<< "$sante")" == "available" ]] || signaler $CRITICAL "santé dégradée"
depuis=$(date -u -d "-${minutes%.*} minutes" +%Y-%m-%dT%H:%M:%SZ)
appel_json "/tasks?statuses=failed&afterFinishedAt=${depuis}&limit=1" echecs
IFS="$SEP" read -r nb_echecs index_fautif motif < <(jq -r '[.total // 0, (.results[0].indexUid // ""), (.results[0].error.message // "" | gsub("\n"; " ") | .[0:140])] | map(tostring) | join("\u001f")' <<< "$echecs")
(( nb_echecs > 0 )) && signaler $WARNING "${nb_echecs} tâche(s) en échec en ${minutes} min, la dernière sur ${index_fautif:-tout le serveur} : ${motif}"
appel_json "/tasks?statuses=enqueued,processing&limit=1&reverse=true" file
IFS="$SEP" read -r en_file age < <(jq -r '[.total // 0, (.results[0].enqueuedAt // "" | if . == "" then 0 else (now - (sub("\\.[0-9]+Z$"; "Z") | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime)) | floor end)] | map(tostring) | join("\u001f")' <<< "$file")
comparer "$en_file" "$file_warning" "$file_critical" "${en_file} tâches en file"
comparer "$age" "$attente" "" "plus vieille tâche en file depuis $(duree "$age")"
appel_json "/stats" statistiques
IFS="$SEP" read -r taille index documents < <(jq -r '[.databaseSize // 0, (.indexes // {} | length), ([.indexes[]?.numberOfDocuments] | add // 0)] | map(tostring) | join("\u001f")' <<< "$statistiques")
mesure index "$index"
mesure documents "$documents"
mesure taches_en_echec "$nb_echecs" "" 1
mesure taches_en_file "$en_file" "" "$file_warning" "$file_critical"
mesure taille_base "$taille" B
conclure "${index} index, ${documents} document(s), $(octets "$taille"), ${en_file} tâche(s) en file"
