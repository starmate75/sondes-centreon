#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_transmission.sh
# Description : Surveille Transmission : torrents en erreur ou bloqués, place
#               disque et port d'écoute fermé
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_transmission.sh <ip> [-p <n>] [-S] [-k] [-b <n>]
#               [-g <n>] [-G <n>] [-o] [-E <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sur disque plein, Transmission met chaque torrent en erreur l'un après
# l'autre et continue de répondre. La file paraît seulement lente.
#
# Contrôles :
#   - Injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - Torrent en erreur locale (disque, fichiers disparus) → CRITICAL ; refusé
#     par son tracker → WARNING
#   - Téléchargement sans donnée depuis plus de -b heures → WARNING
#   - Répertoire de téléchargement absent → CRITICAL ; place libre
#   - Port fermé, avec -o → WARNING
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/transmission_credentials.conf ; facultatif) :
#   TRANSMISSION_UTILISATEUR="supervision"
#   TRANSMISSION_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_transmission.sh 192.0.2.10
#
#   Disque de petite taille :
#   ./check_transmission.sh 192.0.2.10 -g 5 -G 1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_transmission.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9091
https=0
insecure=0
bloques=24
libre_warn=20
libre_crit=5
exiger_port=0
exclusion=""
fichier_creds="/etc/centreon/transmission_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Transmission (premier argument)
  -p  Port (défaut 9091)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -b  Heures sans donnée reçue avant de dire un téléchargement bloqué (défaut
      24)
  -g  Place libre en Go, WARNING en dessous (défaut 20)
  -G  Place libre en Go, CRITICAL en dessous (défaut 5)
  -o  Contrôler que le port d'écoute est ouvert depuis Internet (interroge un
      service extérieur)
  -E  Expression régulière des torrents à ignorer
  -C  Fichier d'identifiants (défaut
      /etc/centreon/transmission_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skb:g:G:oE:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        b) bloques="$OPTARG" ;;
        g) libre_warn="$OPTARG" ;;
        G) libre_crit="$OPTARG" ;;
        o) exiger_port=1 ;;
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
prefixe="Transmission ${hote}"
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

[[ -n "${TRANSMISSION_UTILISATEUR:-}" ]] && compte_curl "$TRANSMISSION_UTILISATEUR" "${TRANSMISSION_MOT_DE_PASSE:-}"

# Une première réponse 409 donne le jeton de session exigé ensuite
appel /transmission/rpc accueil "409"
jeton=$(sed -nE 's/.*X-Transmission-Session-Id: ([A-Za-z0-9]+).*/\1/p' <<< "$accueil" | head -1)
[[ -n "$jeton" ]] && entete_curl "X-Transmission-Session-Id: ${jeton}"
# Appelle une méthode et range ses arguments de réponse dans la variable nommée $1
demander() {
    local reponse_lue
    appel_json /transmission/rpc reponse_lue "" --data "$2"
    [[ "$(jq -r '.result' <<< "$reponse_lue")" == "success" ]] || { [[ "${3:-}" == "facultatif" ]] && return 1; echo "UNKNOWN - ${prefixe} : demande refusée ($(jq -r '.result // "?"' <<< "$reponse_lue" | tr '|\n' '/ ' | cut -c1-100))"; exit $UNKNOWN; }
    printf -v "$1" '%s' "$(jq -c '.arguments' <<< "$reponse_lue")"
}
demander session '{"method":"session-get","arguments":{"fields":["version","download-dir","peer-port"]}}'
IFS="$SEP" read -r version repertoire port_ecoute < <(jq -r '[(.version // "" | split(" ")[0]), (."download-dir" // ""), (."peer-port" // "")] | map(tostring) | join("\u001f")' <<< "$session")
wait $! || lecture_ratee
[[ -z "$version" ]] && lecture_ratee
demander liste '{"method":"torrent-get","arguments":{"fields":["name","status","error","errorString","percentDone","activityDate","addedDate","rateDownload"]}}'
total=0; actifs=0; erreurs=0; bloques_vus=0; debit=0
while IFS="$SEP" read -r nom situation erreur detail fait inactif vitesse; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); debit=$((debit + vitesse))
    case $erreur in
        3) erreurs=$((erreurs + 1)); signaler $CRITICAL "« ${nom:0:50} » : ${detail:0:80}"; continue ;;
        1|2) erreurs=$((erreurs + 1)); signaler $WARNING "« ${nom:0:50} » : ${detail:0:80}"; continue ;;
    esac
    [[ "$situation" == "4" ]] || continue
    actifs=$((actifs + 1))
    if (( inactif > ${bloques%.*} * 3600 )); then
        bloques_vus=$((bloques_vus + 1)); signaler $WARNING "« ${nom:0:50} » bloqué à ${fait} % depuis $(duree "$inactif")"
    fi
done < <(jq -r '.torrents[]? | [(.name | gsub("[\n\t]"; " ")), .status, (.error // 0), (.errorString // "" | gsub("[\n\t]"; " ")), (.percentDone * 100 | floor), (now - (if (.activityDate // 0) > 0 then .activityDate else (.addedDate // now) end) | floor), (.rateDownload // 0)] | map(tostring) | join("\u001f")' <<< "$liste")
wait $! || lecture_ratee
place=""
if [[ -n "$repertoire" ]] && demander espace "$(jq -nc --arg p "$repertoire" '{method: "free-space", arguments: {path: $p}}')" facultatif; then
    place=$(jq -r '."size-bytes" // -1' <<< "$espace")
fi
if [[ -z "$place" || "$place" == -* ]]; then signaler $CRITICAL "répertoire de téléchargement absent (${repertoire})"; place=""
else
    libre=$(LC_ALL=C awk -v o="$place" 'BEGIN { printf "%.1f", o / 1073741824 }')
    comparer_bas "$libre" "$libre_warn" "$libre_crit" "place libre de ${libre} Go"
    mesure place_libre "$place" B
fi
if (( exiger_port == 1 )); then
    demander ouverture '{"method":"port-test"}' facultatif && [[ "$(jq -r '."port-is-open"' <<< "$ouverture")" == "false" ]] && signaler $WARNING "port ${port_ecoute} fermé depuis Internet"
fi
mesure torrents "$total"
mesure en_telechargement "$actifs"
mesure en_erreur "$erreurs"
mesure bloques "$bloques_vus"
mesure debit "$debit" B
conclure "version ${version}, ${total} torrent(s) dont ${actifs} en téléchargement à $(octets "$debit")/s, $(octets "$place") libres"
