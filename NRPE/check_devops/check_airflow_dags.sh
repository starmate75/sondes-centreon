#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_airflow_dags.sh
# Description : Contrôle les DAG d'un serveur Apache Airflow 2 ou 3 : dernière
#               exécution en échec, fichiers illisibles et exécutions qui n'en
#               finissent pas
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_airflow_dags.sh <ip> [-p <n>] [-S] [-k] [-x <valeur>]
#               [-j <n>] [-m <n>] [-b <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un fichier Python qui ne s'importe plus fait disparaître son DAG de
# l'ordonnancement : plus d'exécution, donc plus d'échec. La sonde contrôle les
# erreurs d'import en même temps que la dernière exécution de chaque DAG actif.
#
# Contrôles :
#   - fichier de DAG illisible (erreur d'import) → CRITICAL, avec le message
#   - dernière exécution terminée d'un DAG en échec → CRITICAL
#   - exécution en cours depuis plus de -m minutes (défaut 720) → WARNING
#   - DAG en pause ignorés ; aucun DAG visible → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/airflow_credentials.conf) :
# Rôle Viewer ; Airflow 2 : module basic_auth activé dans auth_backends :
#   AIRFLOW_USER="..."
#   AIRFLOW_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_airflow_dags.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_airflow_dags.sh $HOSTADDRESS$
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
exclusion=""
jours=7
minutes=720
chemin=""
fichier_creds="/etc/centreon/airflow_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Airflow DAG (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -x  Expression régulière des DAG à ignorer, sur leur identifiant
  -j  Période examinée, en jours (défaut 7)
  -m  Durée d'une exécution en cours avant WARNING, en minutes (défaut 720)
  -b  Préfixe d'URL d'Airflow, par exemple /airflow (vide par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/airflow_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skx:j:m:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        x) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours minutes delai; do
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
for variable in AIRFLOW_USER AIRFLOW_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Airflow DAG ${hote}"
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
# Airflow 3 délivre un jeton ; Airflow 2 ne connaît pas cette route et prend le
# compte directement. La demande passe par l'entrée standard, pas en argument
appel "/auth/token" reponse_jeton "201 400 401 404 405 422" -X POST -H 'Content-Type: application/json' --data @- \
    < <(printf '%s\n%s' "$AIRFLOW_USER" "$AIRFLOW_PASS" | jq -R . | jq -s '{username: .[0], password: .[1]}')
if [[ "$code_http" == "201" || "$code_http" == "200" ]]; then
    racine="/api/v2"
    entete_curl "Authorization: Bearer $(jq -r '.access_token' <<< "$reponse_jeton")"
elif [[ "$code_http" == "401" ]]; then
    echo "UNKNOWN - ${prefixe} : compte ${AIRFLOW_USER} refusé"
    exit $UNKNOWN
else
    racine="/api/v1"
    compte_curl "$AIRFLOW_USER" "$AIRFLOW_PASS"
fi

maintenant=$(date +%s)
appel_json "${racine}/importErrors?limit=20" erreurs
while IFS="$SEP" read -r fichier texte; do
    [[ -n "$fichier" ]] && signaler $CRITICAL "fichier ${fichier##*/} illisible : ${texte}"
done < <(jq -r '.import_errors[]? | [.filename, (.stack_trace // "" | rtrimstr("\n") | split("\n") | last // "" | .[0:120])] | join("\u001f")' <<< "$erreurs")

dags=" "; nb_dags=0; decalage=0
while (( decalage < 1000 )); do
    appel_json "${racine}/dags?limit=100&offset=${decalage}" lot
    while IFS="$SEP" read -r dag pause; do
        [[ -z "$dag" || "$pause" == "true" ]] && continue
        [[ -n "$exclusion" && "$dag" =~ $exclusion ]] && continue
        dags+="${dag} "; nb_dags=$((nb_dags + 1))
    done < <(jq -r '.dags[] | [.dag_id, (.is_paused | tostring)] | join("\u001f")' <<< "$lot")
    (( $(jq '.dags | length' <<< "$lot") < 100 )) && break
    decalage=$((decalage + 100))
done
(( nb_dags == 0 && etat == OK )) && { echo "UNKNOWN - ${prefixe} : aucun DAG actif visible avec ce compte"; exit $UNKNOWN; }

depuis=$(date -u -d "-${jours%.*} days" +%FT%TZ)
en_echec=0; en_cours=0; executions="[]"; decalage=0
# Les plus récentes d'abord : la première vue de chaque DAG est la bonne
while (( decalage < 1000 )); do
    appel_json "${racine}/dags/~/dagRuns?limit=100&offset=${decalage}&order_by=-start_date&start_date_gte=${depuis}" lot
    executions=$(jq -c -s '.[0] + [.[1].dag_runs[] | {dag_id, state, start_date, end_date}]' <<< "${executions}${lot}")
    (( $(jq '.dag_runs | length' <<< "$lot") < 100 )) && break
    decalage=$((decalage + 100))
done
while IFS="$SEP" read -r dag statut quand; do
    [[ -z "$dag" || "$dags" != *" ${dag} "* ]] && continue
    age=$((maintenant - $(date -d "$quand" +%s)))
    if [[ "$statut" == "failed" ]]; then
        en_echec=$((en_echec + 1)); signaler $CRITICAL "DAG ${dag} en échec il y a $(duree "$age")"
    elif [[ "$statut" == "running" ]]; then
        en_cours=$((en_cours + 1))
        (( age > ${minutes%.*} * 60 )) && signaler $WARNING "DAG ${dag} en cours depuis $(duree "$age")"
    fi
done < <(jq -r '(([.[] | select(.state == "failed" or .state == "success")] | group_by(.dag_id)[] | max_by(.start_date) | [.dag_id, .state, .end_date // .start_date]),
    (.[] | select(.state == "running" and .start_date != null) | [.dag_id, .state, .start_date])) | join("\u001f")' <<< "$executions")
mesure dags "$nb_dags"
mesure dags_en_echec "$en_echec" "" "" 1
mesure fichiers_illisibles "$(jq '.total_entries // 0' <<< "$erreurs")" "" "" 1
mesure executions_en_cours "$en_cours"
conclure "${nb_dags} DAG actif(s) sans échec, tous les fichiers lisibles, ${en_cours} exécution(s) en cours"
