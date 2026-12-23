#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tasmota.sh
# Description : Surveille un module Tasmota : signal WiFi, MQTT, redémarrages
#               anormaux, température et puissance
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_tasmota.sh <ip> [-p <n>] [-S] [-k] [-s <n>] [-q <n>]
#               [-r <n>] [-w <n>] [-W <n>] [-a] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un module en limite de portée WiFi répond encore à l'interface web, mais perd
# ses commandes MQTT plusieurs fois par jour. Le compteur de reconnexions le
# trahit bien avant la panne.
#
# Contrôles :
#   - Module injoignable → CRITICAL
#   - Redémarrage récent, ou dû au chien de garde ou à une exception → WARNING
#   - Signal WiFi faible, reconnexions MQTT trop fréquentes → WARNING
#   - Température du processeur (ESP32) et puissance mesurée
#   - Sortie éteinte, avec -a → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/tasmota_credentials.conf ;
# facultatif) :
#   TASMOTA_UTILISATEUR="admin"
#   TASMOTA_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_tasmota.sh 192.0.2.10
#
#   Prise du serveur, qui doit rester allumée :
#   ./check_tasmota.sh 192.0.2.10 -a -W 400
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_tasmota.sh $HOSTADDRESS$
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
signal_warn=25
coupures=10
redemarrage=15
temp_warn=75
puissance_warn=""
exiger_allume=0
fichier_creds="/etc/centreon/tasmota_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Tasmota (premier argument)
  -p  Port (défaut 80)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -s  Qualité du signal WiFi en %, WARNING en dessous (défaut 25)
  -q  Reconnexions MQTT par jour de marche, WARNING (défaut 10)
  -r  Démarré depuis moins de tant de minutes, WARNING (défaut 15)
  -w  Température du processeur en °C, WARNING (défaut 75)
  -W  Puissance consommée en W, WARNING (défaut : seulement mesurée)
  -a  Signaler une sortie éteinte (prise qui doit toujours alimenter)
  -C  Fichier d'identifiants (défaut /etc/centreon/tasmota_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sks:q:r:w:W:aC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        s) signal_warn="$OPTARG" ;;
        q) coupures="$OPTARG" ;;
        r) redemarrage="$OPTARG" ;;
        w) temp_warn="$OPTARG" ;;
        W) puissance_warn="$OPTARG" ;;
        a) exiger_allume=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port signal_warn coupures redemarrage temp_warn puissance_warn delai; do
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
prefixe="Tasmota ${hote}"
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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

if [[ -n "${TASMOTA_MOT_DE_PASSE:-}" ]]; then
    # Tasmota attend le compte dans la requête : il passe par la configuration curl
    for parametre in "user=${TASMOTA_UTILISATEUR:-admin}" "password=${TASMOTA_MOT_DE_PASSE}"; do
        parametre=${parametre//\\/\\\\}
        printf 'data-urlencode = "%s"\n' "${parametre//\"/\\\"}" >> "$config_curl"
    done
fi

appel_json /cm statut "" -G --data-urlencode "cmnd=Status 0"
jq -e '.StatusSTS' <<< "$statut" >/dev/null 2>&1 || {
    jq -e '.WARNING' <<< "$statut" >/dev/null 2>&1 && { echo "UNKNOWN - ${prefixe} : compte absent ou refusé"; exit $UNKNOWN; }
    lecture_ratee
}
IFS="$SEP" read -r nom version marche signal dbm mqtt cause temperature puissance sorties eteintes < <(jq -r '.StatusSTS as $s | [((.Status.FriendlyName // [""])[0]), (.StatusFWR.Version // "?"), ($s.UptimeSec // ""), ($s.Wifi.RSSI // ""), ($s.Wifi.Signal // ""), ($s.MqttCount // 0), (.StatusPRM.RestartReason // ""),
    (.StatusSNS.ESP32.Temperature // ""), (.StatusSNS.ENERGY.Power // "" | if type == "array" then add else . end), ([$s | to_entries[] | select(.key | test("^POWER[0-9]*$"))] | length), ([$s | to_entries[] | select((.key | test("^POWER[0-9]*$")) and .value == "OFF")] | length)] | map(tostring) | join("\u001f")' <<< "$statut")
wait $! || lecture_ratee
[[ "$marche" =~ ^[0-9]+$ ]] || lecture_ratee
case $cause in
    *atchdog*|*xception*|*anic*|*rownout*) signaler $WARNING "dernier redémarrage anormal (${cause})" ;;
esac
(( marche < ${redemarrage%.*} * 60 )) && signaler $WARNING "redémarré il y a $(duree "$marche")"
if [[ "$signal" =~ ^[0-9]+$ ]]; then
    comparer_bas "$signal" "$signal_warn" "" "signal WiFi à ${signal} % (${dbm} dBm)"
    mesure signal "$signal" % "$signal_warn"
fi
# La première connexion n'est pas une coupure ; en dessous d'un jour, compter un jour entier
reconnexions=$(LC_ALL=C awk -v n="$mqtt" -v m="$marche" 'BEGIN { j = m / 86400; if (j < 1) j = 1; printf "%.1f", (n > 1 ? n - 1 : 0) / j }')
comparer "$reconnexions" "$coupures" "" "${reconnexions} reconnexions MQTT par jour"
mesure reconnexions_mqtt "$reconnexions" "" "$coupures"
if [[ "$temperature" =~ ^[0-9.]+$ ]]; then
    comparer "$temperature" "$temp_warn" "" "processeur à ${temperature} °C"
    mesure temperature "$temperature" "" "$temp_warn"
fi
if [[ "$puissance" =~ ^[0-9.]+$ ]]; then
    comparer "$puissance" "$puissance_warn" "" "puissance de ${puissance} W"
    mesure puissance "$puissance" W "$puissance_warn"
fi
(( exiger_allume == 1 && eteintes > 0 )) && signaler $CRITICAL "${eteintes} sortie(s) éteinte(s)"
mesure duree_marche "$marche" s
conclure "${nom:+${nom}, }version ${version%%(*}, en marche depuis $(duree "$marche"), signal à ${signal:-?} %$( (( sorties > 0 )) && echo ", $((sorties - eteintes)) sortie(s) allumée(s) sur ${sorties}")$([[ "$puissance" =~ ^[0-9.]+$ ]] && echo ", ${puissance} W")"
