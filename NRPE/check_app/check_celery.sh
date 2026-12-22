#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_celery.sh
# Description : Supervise des exécuteurs Celery par l'API de Flower :
#               exécuteurs perdus, longueur des files et tâches en échec
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_celery.sh <ip> [-p <n>] [-S] [-k] [-n <n>] [-w <n>]
#               [-c <n>] [-f <n>] [-e <n>] [-b <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une application Python dont les exécuteurs Celery sont morts continue de
# répondre : elle dépose ses tâches dans une file que personne ne vide.
# Courriels, exports et calculs s'arrêtent là. Flower doit être lancé avec
# --basic-auth, sans quoi son API reste fermée.
#
# Contrôles :
#   - moins de -n exécuteurs en ligne (défaut 1) → CRITICAL
#   - exécuteur connu de Flower mais muet → WARNING
#   - tâches dans une file ≥ -w / -c (défaut 100 / 1000)
#   - tâches en échec sur -f minutes ≥ -e (défaut 1) → WARNING, avec leur nom
#
# Fichier d'identifiants (-C, défaut /etc/centreon/flower_credentials.conf ;
# facultatif) :
# Compte défini par --basic-auth :
#   FLOWER_USER="..."
#   FLOWER_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_celery.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_celery.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5555
https=0
insecure=0
minimum=1
file_warning=100
file_critical=1000
minutes=60
echecs_warning=1
chemin=""
fichier_creds="/etc/centreon/flower_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Flower (premier argument)
  -p  Port (défaut 5555)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Nombre minimal d'exécuteurs en ligne (défaut 1)
  -w  Tâches dans une file avant WARNING (défaut 100)
  -c  Tâches dans une file avant CRITICAL (défaut 1000)
  -f  Période d'observation des tâches en échec, en minutes (défaut 60)
  -e  Tâches en échec sur la période avant WARNING (défaut 1)
  -b  Préfixe d'URL de Flower, par exemple /flower (vide par défaut)
  -C  Fichier d'identifiants (défaut /etc/centreon/flower_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:w:c:f:e:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) minimum="$OPTARG" ;;
        w) file_warning="$OPTARG" ;;
        c) file_critical="$OPTARG" ;;
        f) minutes="$OPTARG" ;;
        e) echecs_warning="$OPTARG" ;;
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
for nombre in port minimum file_warning file_critical minutes echecs_warning delai; do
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
prefixe="Celery ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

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

[[ -n "${FLOWER_USER:-}" ]] && compte_curl "$FLOWER_USER" "${FLOWER_PASS:-}"

base_url+="${chemin%/}"
appel_json "/api/workers?status=true" executeurs
en_ligne=$(jq '[.[] | select(. == true)] | length' <<< "$executeurs")
while read -r nom; do
    [[ -n "$nom" ]] && signaler $WARNING "exécuteur ${nom} muet"
done < <(jq -r 'to_entries[] | select(.value != true) | .key' <<< "$executeurs")
(( en_ligne < ${minimum%.*} )) && signaler $CRITICAL "${en_ligne} exécuteur(s) en ligne, ${minimum} attendu(s) au moins"
appel_json "/api/queues/length" files
total=0
while IFS="$SEP" read -r nom nombre; do
    [[ -z "$nom" ]] && continue
    total=$((total + nombre))
    comparer "$nombre" "$file_warning" "$file_critical" "file ${nom} : ${nombre} tâche(s)"
done < <(jq -r '.active_queues[]? | [.name, .messages // 0] | map(tostring) | join("\u001f")' <<< "$files")
appel_json "/api/tasks?state=FAILURE&limit=1000" taches
IFS="$SEP" read -r echecs noms < <(jq -r --argjson d "$(( $(date +%s) - ${minutes%.*} * 60 ))" '[.[] | select((.failed // .timestamp // 0) >= $d)]
    | [(length | tostring), (group_by(.name) | map("\(.[0].name) \(length)") | .[:5] | join(", "))] | join("\u001f")' <<< "$taches")
comparer "$echecs" "$echecs_warning" "" "${echecs} tâche(s) en échec en ${minutes} min : ${noms}"
mesure executeurs "$en_ligne"
mesure taches_en_file "$total" "" "$file_warning" "$file_critical"
mesure taches_en_echec "$echecs" "" "$echecs_warning"
conclure "${en_ligne} exécuteur(s) en ligne, ${total} tâche(s) en file, aucun échec en ${minutes} min"
