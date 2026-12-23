#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_qbittorrent.sh
# Description : Surveille qBittorrent : torrents en erreur ou bloqués, place
#               disque et connexion au réseau
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_qbittorrent.sh <ip> [-p <n>] [-S] [-k] [-b <n>]
#               [-g <n>] [-G <n>] [-f] [-E <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le tunnel VPN tombe, qBittorrent lié à cette interface se déconnecte et
# attend, sans rien dire. L'état de sa connexion est dans son API.
#
# Le port de l'interface web doit être le même vu du poller que vu de
# qBittorrent : il refuse les requêtes adressées à un autre port, sauf si la
# validation de l'hôte est désactivée.
#
# Contrôles :
#   - Injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - Déconnecté du réseau → CRITICAL ; port fermé → dit, WARNING avec -f
#   - Torrent en erreur ou fichiers manquants → CRITICAL
#   - Téléchargement sans activité depuis plus de -b heures → WARNING
#   - Place libre du répertoire de téléchargement
#
# Fichier d'identifiants (-C, défaut /etc/centreon/qbittorrent_credentials.conf
# ; facultatif) :
#   QBITTORRENT_UTILISATEUR="supervision"
#   QBITTORRENT_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_qbittorrent.sh 192.0.2.10
#
#   Port d'écoute ouvert exigé :
#   ./check_qbittorrent.sh 192.0.2.10 -f
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_qbittorrent.sh $HOSTADDRESS$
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
bloques=24
libre_warn=20
libre_crit=5
exiger_port=0
exclusion=""
fichier_creds="/etc/centreon/qbittorrent_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur qBittorrent (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -b  Heures sans activité avant de dire un téléchargement bloqué (défaut 24)
  -g  Place libre en Go, WARNING en dessous (défaut 20)
  -G  Place libre en Go, CRITICAL en dessous (défaut 5)
  -f  Signaler un port d'écoute fermé (connexion « firewalled »)
  -E  Expression régulière des torrents à ignorer
  -C  Fichier d'identifiants (défaut
      /etc/centreon/qbittorrent_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skb:g:G:fE:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        b) bloques="$OPTARG" ;;
        g) libre_warn="$OPTARG" ;;
        G) libre_crit="$OPTARG" ;;
        f) exiger_port=1 ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port bloques libre_warn libre_crit delai; do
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
prefixe="qBittorrent ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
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
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

# Le cookie de session reste dans un fichier privé, effacé à la sortie
fichier_session=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl" "$fichier_session"' EXIT
if [[ -n "${QBITTORRENT_UTILISATEUR:-}" ]]; then
    for parametre in "username=${QBITTORRENT_UTILISATEUR}" "password=${QBITTORRENT_MOT_DE_PASSE:-}"; do
        parametre=${parametre//\\/\\\\}
        printf 'data-urlencode = "%s"\n' "${parametre//\"/\\\"}" >> "$config_curl"
    done
    appel /api/v2/auth/login connexion "204" -c "$fichier_session"
    # Anciennes versions : un refus répond 200 avec « Fails. »
    [[ "$connexion" == Fails* ]] && { echo "UNKNOWN - ${prefixe} : compte refusé"; exit $UNKNOWN; }
    : > "$config_curl"
    options_curl+=(-b "$fichier_session")
fi

appel /api/v2/app/version version
appel_json /api/v2/sync/maindata donnees
IFS="$SEP" read -r connexion_vue place debit < <(jq -r '.server_state | if . == null then error("forme") else . end | [(.connection_status // ""), (.free_space_on_disk // ""), (.dl_info_speed // 0)] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
case $connexion_vue in
    disconnected) signaler $CRITICAL "déconnecté du réseau" ;;
    firewalled) (( exiger_port == 1 )) && signaler $WARNING "port d'écoute fermé" ;;
esac
appel_json /api/v2/torrents/info liste
total=0; actifs=0; erreurs=0; bloques_vus=0
while IFS="$SEP" read -r nom situation fait inactif; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $situation in
        error) erreurs=$((erreurs + 1)); signaler $CRITICAL "« ${nom:0:50} » en erreur" ;;
        missingFiles) erreurs=$((erreurs + 1)); signaler $CRITICAL "« ${nom:0:50} » : fichiers disparus" ;;
        downloading|stalledDL|metaDL|forcedDL|forcedMetaDL) actifs=$((actifs + 1))
            if (( inactif > ${bloques%.*} * 3600 )); then
                bloques_vus=$((bloques_vus + 1)); signaler $WARNING "« ${nom:0:50} » bloqué à ${fait} % depuis $(duree "$inactif")"
            fi ;;
    esac
done < <(jq -r 'if type != "array" then error("forme") else .[] end | [(.name | gsub("[\n\t]"; " ")), .state, (.progress * 100 | floor), (now - ([.last_activity // 0, .added_on // 0] | max) | floor)] | map(tostring) | join("\u001f")' <<< "$liste")
wait $! || lecture_ratee
if [[ "$place" =~ ^[0-9]+$ ]]; then
    libre=$(LC_ALL=C awk -v o="$place" 'BEGIN { printf "%.1f", o / 1073741824 }')
    comparer_bas "$libre" "$libre_warn" "$libre_crit" "place libre de ${libre} Go"
    mesure place_libre "$place" B
else signaler $CRITICAL "répertoire de téléchargement absent"; place=0; fi
mesure torrents "$total"
mesure en_telechargement "$actifs"
mesure en_erreur "$erreurs"
mesure bloques "$bloques_vus"
mesure debit "$debit" B
conclure "${version}, ${total} torrent(s) dont ${actifs} en téléchargement à $(octets "$debit")/s, $(octets "$place") libres$([[ "$connexion_vue" == "firewalled" ]] && echo ", port d'écoute fermé")"
