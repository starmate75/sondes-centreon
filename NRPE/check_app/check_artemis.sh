#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_artemis.sh
# Description : Supervise un serveur Apache ActiveMQ Artemis par Jolokia :
#               mémoire des adresses, disque, files sans consommateur et files
#               de rebut
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_artemis.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-m <n>] [-r <valeur>] [-x <valeur>] [-b <valeur>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Artemis bloque les producteurs quand l'occupation du disque dépasse
# max-disk-usage (90 % par défaut), sans rien dire aux applications. Les
# messages impossibles à livrer finissent dans DLQ, les messages périmés dans
# ExpiryQueue.
#
# Contrôles :
#   - injoignable, ou serveur arrêté → CRITICAL
#   - mémoire des adresses ≥ -m % (défaut 80) → WARNING, ≥ 95 % → CRITICAL
#   - disque au-delà de la limite max-disk-usage du serveur → CRITICAL ; à
#     moins de 10 points → WARNING
#   - messages d'une file ≥ -w / -c (défaut 1000 / 10000) ; messages sans
#     consommateur → WARNING
#   - message dans une file de rebut (-r) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/artemis_credentials.conf) :
# Compte autorisé sur la console :
#   ARTEMIS_USER="..."
#   ARTEMIS_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_artemis.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_artemis.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8161
https=0
insecure=0
messages_warning=1000
messages_critical=10000
memoire_warning=80
rejets="^(DLQ|ExpiryQueue)"
exclusion="^activemq\."
chemin="/console/jolokia"
fichier_creds="/etc/centreon/artemis_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Artemis (premier argument)
  -p  Port (défaut 8161)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Messages dans une file avant WARNING (défaut 1000)
  -c  Messages dans une file avant CRITICAL (défaut 10000)
  -m  Mémoire des adresses avant WARNING, en % (défaut 80 ; CRITICAL à 95)
  -r  Expression régulière des files de rebut, où tout message alerte (défaut
      ^(DLQ|ExpiryQueue))
  -x  Expression régulière des files à ignorer (défaut ^activemq\.)
  -b  Chemin de Jolokia (défaut /console/jolokia)
  -C  Fichier d'identifiants (défaut /etc/centreon/artemis_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:m:r:x:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) messages_warning="$OPTARG" ;;
        c) messages_critical="$OPTARG" ;;
        m) memoire_warning="$OPTARG" ;;
        r) rejets="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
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
for nombre in port messages_warning messages_critical memoire_warning delai; do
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
for variable in ARTEMIS_USER ARTEMIS_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Artemis ${hote}"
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

compte_curl "$ARTEMIS_USER" "$ARTEMIS_PASS"
# Seule origine admise par la configuration livrée de Jolokia (allow-origin)
options_curl+=(-H 'Origin: http://localhost' -H 'Content-Type: application/json')

appel_json "${chemin}/" reponse "" -d '[
    {"type":"read","mbean":"org.apache.activemq.artemis:broker=*","attribute":["Version","Started","Backup","AddressMemoryUsagePercentage","DiskStoreUsage","MaxDiskUsage","ConnectionCount","TotalMessageCount"],"config":{"ignoreErrors":true}},
    {"type":"read","mbean":"org.apache.activemq.artemis:broker=*,component=addresses,address=*,subcomponent=queues,routing-type=*,queue=*","attribute":["Name","MessageCount","ConsumerCount"],"config":{"ignoreErrors":true}}]'
jq -e '.[0].status == 200' <<< "$reponse" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : objet du serveur illisible par Jolokia ($(jq -r '(if type == "array" then .[0] else . end).error // "sans détail"' <<< "$reponse" | cut -c1-120))"; exit $UNKNOWN; }
IFS="$SEP" read -r version demarre secours memoire disque disque_max connexions messages < <(jq -r '.[0].value | to_entries[0].value | [.Version // "?", .Started // false, .Backup // false, .AddressMemoryUsagePercentage // 0, .DiskStoreUsage // 0, .MaxDiskUsage // 0, .ConnectionCount // 0, .TotalMessageCount // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
role=""
[[ "$secours" == "true" ]] && role=" (serveur de secours)"
[[ "$demarre" == "true" || "$secours" == "true" ]] || signaler $CRITICAL "serveur arrêté"
comparer "$memoire" "$memoire_warning" 95 "mémoire des adresses à ${memoire} %"
# Fraction (0,42) selon les versions, pourcentage sinon
disque=$(LC_ALL=C awk -v d="$disque" 'BEGIN { printf "%.0f", (d <= 1) ? d * 100 : d }')
if (( disque_max > 0 )); then
    comparer "$disque" "$((disque_max - 10))" "$disque_max" "disque à ${disque} %, producteurs bloqués à ${disque_max} %"
fi
files=0
while IFS="$SEP" read -r nom nombre consommateurs; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    files=$((files + 1))
    (( nombre == 0 )) && continue
    if [[ -n "$rejets" && "$nom" =~ $rejets ]]; then signaler $WARNING "file de rebut ${nom} : ${nombre} message(s)"; continue; fi
    (( consommateurs == 0 )) && signaler $WARNING "file ${nom} : ${nombre} message(s) et aucun consommateur"
    comparer "$nombre" "$messages_warning" "$messages_critical" "file ${nom} : ${nombre} message(s) en attente"
done < <(jq -r '.[1].value // {} | .[]? | [.Name, .MessageCount // 0, .ConsumerCount // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
mesure memoire "$memoire" % "$memoire_warning" 95
mesure disque "$disque" % "" "$disque_max"
mesure connexions "$connexions"
mesure messages "$messages"
mesure files "$files"
conclure "version ${version}${role}, ${files} file(s), ${messages} message(s), ${connexions} connexion(s), disque à ${disque} %"
