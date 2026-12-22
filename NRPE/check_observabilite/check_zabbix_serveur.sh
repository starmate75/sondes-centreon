#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zabbix_serveur.sh
# Description : Supervise un serveur Zabbix par son API : battement du serveur,
#               file de collecte en retard, éléments non pris en charge et
#               proxys muets
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zabbix_serveur.sh <ip> [-p <n>] [-S] [-k] [-b <valeur>]
#               [-a <n>] [-w <n>] [-c <n>] [-u <n>] [-x <n>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'interface web de Zabbix répond même quand le serveur est arrêté : elle ne
# lit que la base. La sonde contrôle donc le battement que le serveur y écrit,
# puis la file d'attente, qui grossit dès que les collecteurs ne suivent plus.
#
# Contrôles :
#   - injoignable, ou base illisible → CRITICAL
#   - aucun serveur actif, ou battement plus vieux que -a secondes (défaut 120)
#     → CRITICAL
#   - serveur d'une grappe marqué indisponible → WARNING
#   - éléments en retard de plus de 10 minutes ≥ -w / -c (défaut 50 / 500),
#     d'après l'élément zabbix[queue,10m]
#   - proxy sans contact depuis -x secondes (défaut 300) → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/zabbix_credentials.conf) :
# Jeton d'API d'un compte Super admin ; Zabbix 6.4 et plus :
#   ZABBIX_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_zabbix_serveur.sh 192.0.2.10
#
#   Interface à la racine du serveur web :
#   ./check_zabbix_serveur.sh 192.0.2.10 -p 8080 -b /
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_zabbix_serveur.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=80
https=0
insecure=0
chemin="/zabbix"
age=120
file_warning=50
file_critical=500
non_geres=""
age_proxy=300
fichier_creds="/etc/centreon/zabbix_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Zabbix (premier argument)
  -p  Port (défaut 80)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -b  Chemin de l'interface web (défaut /zabbix ; / si elle est à la racine)
  -a  Âge maximal du battement du serveur, en secondes (défaut 120)
  -w  Éléments en retard de plus de 10 min avant WARNING (défaut 50)
  -c  Éléments en retard de plus de 10 min avant CRITICAL (défaut 500)
  -u  Éléments non pris en charge avant WARNING (aucun seuil par défaut)
  -x  Âge maximal du dernier contact d'un proxy, en secondes (défaut 300)
  -C  Fichier d'identifiants (défaut /etc/centreon/zabbix_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skb:a:w:c:u:x:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        b) chemin="$OPTARG" ;;
        a) age="$OPTARG" ;;
        w) file_warning="$OPTARG" ;;
        c) file_critical="$OPTARG" ;;
        u) non_geres="$OPTARG" ;;
        x) age_proxy="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age file_warning file_critical non_geres age_proxy delai; do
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
[[ -n "${ZABBIX_TOKEN:-}" ]] || { echo "UNKNOWN - ZABBIX_TOKEN absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Zabbix ${hote}"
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

entete_curl "Authorization: Bearer ${ZABBIX_TOKEN}"

base_url+="${chemin%/}"
# Appelle une méthode de l'API et range son résultat dans la variable nommée $3
methode() {
    local contenu_methode erreur
    appel_json "/api_jsonrpc.php" contenu_api "" -H 'Content-Type: application/json-rpc' \
        -d "{\"jsonrpc\":\"2.0\",\"method\":\"$1\",\"params\":$2,\"id\":1}"
    # shellcheck disable=SC2154
    erreur=$(jq -r '.error // empty | "\(.message) \(.data)"' <<< "$contenu_api")
    [[ -n "$erreur" ]] && { echo "UNKNOWN - ${prefixe} : $1 refusé (${erreur:0:140})"; exit $UNKNOWN; }
    contenu_methode=$(jq -c '.result' <<< "$contenu_api")
    printf -v "$3" '%s' "$contenu_methode"
}
maintenant=$(date +%s)
methode hanode.get '{"output":["name","address","lastaccess","status"]}' noeuds
actifs=0; battement=""
while IFS="$SEP" read -r nom contact statut; do
    [[ -z "$contact" ]] && continue
    case $statut in
        3) actifs=$((actifs + 1)); battement=$((maintenant - contact)) ;;
        2) signaler $WARNING "serveur ${nom} indisponible, muet depuis $(duree $((maintenant - contact)))" ;;
        1) signaler $WARNING "serveur ${nom} arrêté" ;;
    esac
done < <(jq -r '.[] | [(if .name == "" then .address else .name end), .lastaccess, .status] | map(tostring) | join("\u001f")' <<< "$noeuds")
if (( actifs == 0 )); then
    signaler $CRITICAL "aucun serveur Zabbix actif"
elif (( battement > ${age%.*} )); then
    signaler $CRITICAL "serveur Zabbix muet depuis $(duree "$battement")"
fi

methode item.get '{"output":["lastvalue","lastclock"],"filter":{"key_":"zabbix[queue,10m]","status":0},"templated":false}' file
IFS="$SEP" read -r retard releve < <(jq -r 'map(select(.lastclock != "0")) | max_by(.lastclock | tonumber) // {} | [.lastvalue // "", .lastclock // ""] | join("\u001f")' <<< "$file")
texte_file="file non mesurée (élément zabbix[queue,10m] absent)"
if [[ -n "$retard" ]]; then
    comparer "$retard" "$file_warning" "$file_critical" "${retard} élément(s) en retard de plus de 10 min"
    mesure elements_en_retard "$retard" "" "$file_warning" "$file_critical"
    texte_file="${retard} élément(s) en retard"
    (( maintenant - releve > 900 )) && signaler $WARNING "file mesurée pour la dernière fois il y a $(duree $((maintenant - releve)))"
fi

methode item.get '{"countOutput":true,"filter":{"state":1,"status":0},"monitored":true}' nb_non_geres
nb_non_geres=${nb_non_geres//\"/}
comparer "$nb_non_geres" "$non_geres" "" "${nb_non_geres} élément(s) non pris en charge"
methode proxy.get '{"output":"extend"}' proxys
nb_proxys=0
while IFS="$SEP" read -r nom contact; do
    [[ -z "$nom" ]] && continue
    nb_proxys=$((nb_proxys + 1))
    if [[ "$contact" == "0" ]]; then
        signaler $CRITICAL "proxy ${nom} jamais vu"
    elif (( maintenant - contact > ${age_proxy%.*} )); then
        signaler $CRITICAL "proxy ${nom} muet depuis $(duree $((maintenant - contact)))"
    fi
done < <(jq -r '.[] | [(.name // .host), (.lastaccess // "0")] | map(tostring) | join("\u001f")' <<< "$proxys")
mesure battement "${battement:-0}" s "" "$age"
mesure elements_non_geres "$nb_non_geres" "" "$non_geres"
mesure proxys "$nb_proxys"
conclure "serveur actif (battement de ${battement} s), ${texte_file}, ${nb_non_geres} non pris en charge, ${nb_proxys} proxy(s)"
