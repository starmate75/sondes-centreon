#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_shelly.sh
# Description : Surveille un module Shelly, toutes générations : température,
#               surcharge, signal WiFi, MQTT et redémarrages
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_shelly.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-s <valeur>] [-b <n>] [-r <n>] [-m] [-a] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un Shelly encastré derrière un interrupteur chauffe avec la charge. Il se
# coupe de lui-même vers 95 °C, et l'éclairage avec lui : mieux vaut le voir
# monter.
#
# Contrôles :
#   - Module injoignable → CRITICAL
#   - Température interne, surchauffe ou surcharge signalée → CRITICAL
#   - Signal WiFi faible, pile faible → WARNING
#   - Redémarré depuis peu → WARNING : coupure de courant ou plantage
#   - Sortie éteinte avec -a, courtier MQTT perdu avec -m
#
# Fichier d'identifiants (-C, défaut /etc/centreon/shelly_credentials.conf ;
# facultatif) :
#   SHELLY_UTILISATEUR="admin"
#   SHELLY_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_shelly.sh 192.0.2.10
#
#   Prise du congélateur, qui doit rester allumée :
#   ./check_shelly.sh 192.0.2.10 -a
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_shelly.sh $HOSTADDRESS$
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
temp_warn=75
temp_crit=90
signal_warn="-80"
pile_warn=20
redemarrage=15
exiger_mqtt=0
exiger_allume=0
fichier_creds="/etc/centreon/shelly_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Shelly (premier argument)
  -p  Port (défaut 80)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Température interne en °C, WARNING (défaut 75)
  -c  Température interne en °C, CRITICAL (défaut 90)
  -s  Signal WiFi en dBm, WARNING en dessous (défaut -80)
  -b  Pile en %, WARNING en dessous (défaut 20)
  -r  Démarré depuis moins de tant de minutes, WARNING (défaut 15)
  -m  Signaler un module déconnecté de son courtier MQTT
  -a  Signaler une sortie éteinte (prise qui doit toujours alimenter)
  -C  Fichier d'identifiants (défaut /etc/centreon/shelly_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:s:b:r:maC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) temp_warn="$OPTARG" ;;
        c) temp_crit="$OPTARG" ;;
        s) signal_warn="$OPTARG" ;;
        b) pile_warn="$OPTARG" ;;
        r) redemarrage="$OPTARG" ;;
        m) exiger_mqtt=1 ;;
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
for nombre in port temp_warn temp_crit pile_warn redemarrage delai; do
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
prefixe="Shelly ${hote}"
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

if [[ -n "${SHELLY_MOT_DE_PASSE:-}" ]]; then
    compte_curl "${SHELLY_UTILISATEUR:-admin}" "$SHELLY_MOT_DE_PASSE"
    # Authentification simple en première génération, par condensat ensuite
    options_curl+=(--anyauth)
fi

[[ "$signal_warn" =~ ^(-[0-9]+)?$ ]] || { echo "UNKNOWN - Signal attendu en dBm, donc négatif : ${signal_warn}"; exit $UNKNOWN; }
appel_json /shelly identite
generation=$(jq -r '.gen // 1' <<< "$identite")
if (( generation >= 2 )); then
    appel_json /rpc/Shelly.GetStatus statut
    # Même forme pour toutes les générations : la suite ne les distingue plus
    normalise=$(jq -c '{marche: .sys.uptime, signal: (.wifi.rssi // null), mqtt: (.mqtt.connected // null), maj: (.sys.available_updates.stable.version // ""), relancer: (.sys.restart_required // false),
        temperature: ([.[] | objects | .temperature? | objects | .tC? | numbers] | max), puissance: ([to_entries[] | select(.key | test("^(switch|pm1|em1|cover|light):")) | .value | (.apower // .act_power) | numbers] | add),
        pile: ([to_entries[] | select(.key | startswith("devicepower:")) | .value.battery.percent | numbers] | min),
        sorties: [to_entries[] | select(.key | test("^(switch|light):")) | {nom: .key, allumee: .value.output}],
        defauts: [to_entries[] | .key as $k | .value | objects | .errors[]? | $k + " : " + tostring]}' <<< "$statut")
else
    appel_json /status statut
    normalise=$(jq -c '{marche: .uptime, signal: (.wifi_sta.rssi // null), mqtt: (.mqtt.connected // null), maj: (if .update.has_update == true then (.update.new_version // "disponible") else "" end), relancer: false,
        temperature: (.temperature // .tmp.tC // null), puissance: ([.meters[]?.power, .emeters[]?.power | numbers] | add), pile: (.bat.value // null),
        sorties: [(.relays // .lights // [])[] | {nom: "sortie", allumee: .ison}],
        defauts: [(if .overtemperature == true then "surchauffe" else empty end), (if .overload == true then "surcharge" else empty end), (.relays[]? | select(.overpower == true) | "surcharge de la sortie")]}' <<< "$statut")
fi
IFS="$SEP" read -r marche signal mqtt maj relancer temperature puissance pile eteintes sorties defauts < <(jq -r '[.marche, .signal, .mqtt, .maj, .relancer, .temperature, (.puissance | if . then (. * 10 | round / 10) else . end), .pile, ([.sorties[] | select(.allumee == false)] | length), (.sorties | length), (.defauts | join(", "))] | map(if . == null then "" else tostring end) | join("\u001f")' <<< "$normalise")
wait $! || lecture_ratee
[[ "$marche" =~ ^[0-9]+$ ]] || lecture_ratee
[[ -n "$defauts" ]] && signaler $CRITICAL "défaut signalé : ${defauts}"
if [[ -n "$temperature" ]]; then
    comparer "$temperature" "$temp_warn" "$temp_crit" "température interne de ${temperature} °C"
    mesure temperature "$temperature" "" "$temp_warn" "$temp_crit"
fi
if [[ -n "$signal" && "$signal" != "0" ]]; then
    [[ -n "$signal_warn" ]] && (( signal < signal_warn )) && signaler $WARNING "signal WiFi faible, ${signal} dBm"
    perfdata+="'signal'=${signal};;; "
fi
[[ -n "$pile" ]] && { comparer_bas "$pile" "$pile_warn" "" "pile à ${pile} %"; mesure pile "$pile" %; }
(( marche < ${redemarrage%.*} * 60 )) && signaler $WARNING "redémarré il y a $(duree "$marche")"
[[ "$relancer" == "true" ]] && signaler $WARNING "redémarrage nécessaire pour appliquer les réglages"
(( exiger_mqtt == 1 )) && [[ "$mqtt" != "true" ]] && signaler $WARNING "déconnecté du courtier MQTT"
(( exiger_allume == 1 && eteintes > 0 )) && signaler $CRITICAL "${eteintes} sortie(s) éteinte(s)"
[[ -n "$puissance" ]] && mesure puissance "$puissance" W
mesure duree_marche "$marche" s
conclure "génération ${generation}, en marche depuis $(duree "$marche")${temperature:+, ${temperature} °C}$( (( sorties > 0 )) && echo ", $((sorties - eteintes)) sortie(s) allumée(s) sur ${sorties}")${puissance:+, ${puissance} W}${maj:+, micrologiciel ${maj} disponible}"
