#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rabbitmq_files.sh
# Description : Passe en revue toutes les files d'un serveur RabbitMQ :
#               accumulation, file sans consommateur, messages rejetés, file
#               arrêtée
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rabbitmq_files.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-c <n>] [-r <valeur>] [-v <valeur>] [-x <valeur>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# check_rabbitmq.sh surveille une file ou un total. Cette sonde les parcourt
# toutes et nomme les fautives : une file oubliée par son consommateur ne se
# voit pas dans un total, et les files de rebut (dead letter) ne sont lues par
# personne.
#
# Contrôles :
#   - messages d'une file ≥ -w / -c (défaut 1000 / 10000)
#   - file contenant des messages, sans aucun consommateur → WARNING
#   - message dans une file de rebut (-r) → WARNING
#   - file arrêtée ou sans majorité → CRITICAL
#   - aucune file visible → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/rabbitmq_credentials.conf) :
# Compte avec l'étiquette monitoring et un droit de lecture :
#   RABBITMQ_USER="..."
#   RABBITMQ_PASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_rabbitmq_files.sh 192.0.2.10
#
#   Un seul hôte virtuel :
#   ./check_rabbitmq_files.sh 192.0.2.10 -v production -w 200 -c 2000
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_rabbitmq_files.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=15672
https=0
insecure=0
messages_warning=1000
messages_critical=10000
rejets="(dead|dlq|error|erreur)"
espace=""
exclusion=""
fichier_creds="/etc/centreon/rabbitmq_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur RabbitMQ (premier argument)
  -p  Port (défaut 15672)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Messages dans une file avant WARNING (défaut 1000)
  -c  Messages dans une file avant CRITICAL (défaut 10000)
  -r  Expression régulière des files de rebut, où tout message alerte (défaut
      (dead|dlq|error|erreur), sans tenir compte de la casse)
  -v  Hôte virtuel à contrôler (tous par défaut)
  -x  Expression régulière des files à ignorer, sous la forme hôte virtuel/file
  -C  Fichier d'identifiants (défaut /etc/centreon/rabbitmq_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:r:v:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) messages_warning="$OPTARG" ;;
        c) messages_critical="$OPTARG" ;;
        r) rejets="$OPTARG" ;;
        v) espace="$OPTARG" ;;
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
for nombre in port messages_warning messages_critical delai; do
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
for variable in RABBITMQ_USER RABBITMQ_PASSWORD; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="RabbitMQ files ${hote}"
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

compte_curl "$RABBITMQ_USER" "$RABBITMQ_PASSWORD"

route="/api/queues"
[[ -n "$espace" ]] && route+="/$(jq -rn --arg v "$espace" '$v | @uri')"
appel_json "${route}?columns=vhost,name,messages,consumers,state" reponse
total=0; messages_total=0; pire=0; orphelines=0
while IFS="$SEP" read -r nom messages consommateurs etat_file; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    messages_total=$((messages_total + messages))
    (( messages > pire )) && pire=$messages
    case $etat_file in
        down|stopped|crashed|minority) signaler $CRITICAL "file ${nom} ${etat_file}"; continue ;;
    esac
    (( messages == 0 )) && continue
    if [[ -n "$rejets" && "${nom,,}" =~ ${rejets,,} ]]; then
        signaler $WARNING "file de rebut ${nom} : ${messages} message(s)"
        continue
    fi
    if (( consommateurs == 0 )); then
        orphelines=$((orphelines + 1))
        signaler $WARNING "file ${nom} : ${messages} message(s) et aucun consommateur"
    fi
    comparer "$messages" "$messages_warning" "$messages_critical" "file ${nom} : ${messages} message(s) en attente"
done < <(jq -r '.[] | [(.vhost + "/" + .name), .messages // 0, .consumers // 0, .state // ""] | map(tostring) | join("\u001f")' <<< "$reponse")
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune file visible avec ce compte et ces filtres"; exit $UNKNOWN; }
mesure files "$total"
mesure messages "$messages_total"
mesure file_la_plus_longue "$pire" "" "$messages_warning" "$messages_critical"
mesure files_sans_consommateur "$orphelines" "" 1
conclure "${total} file(s), ${messages_total} message(s) en attente, file la plus longue : ${pire}"
