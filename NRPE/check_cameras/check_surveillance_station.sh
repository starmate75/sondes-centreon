#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_surveillance_station.sh
# Description : Surveille Surveillance Station sur un NAS Synology : caméras
#               déconnectées et enregistrements arrêtés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_surveillance_station.sh <ip> [-p <n>] [-H] [-k]
#               [-r <n>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Surveillance Station prévient des coupures par notification, si elle est
# réglée et si le NAS est joignable. La sonde relit l'état de chaque caméra et
# la date de son dernier enregistrement : une caméra connectée qui n'enregistre
# plus ne déclenche rien d'autre.
#
# Un compte DSM dédié, avec le seul privilège Surveillance Station en lecture,
# sans double authentification.
#
# Contrôles :
#   - NAS injoignable → CRITICAL ; compte refusé → UNKNOWN, sans nouvel essai
#   - Caméra déconnectée, non autorisée ou sans flux → CRITICAL
#   - Caméra désactivée à la main → comptée, sans alerte
#   - Caméra en marche sans enregistrement depuis plus de -r heures → WARNING
#   - Aucune caméra → UNKNOWN
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/surveillance_station_credentials.conf) :
#   SYNO_UTILISATEUR="supervision"
#   SYNO_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_surveillance_station.sh 192.0.2.10
#
#   Caméras qui n'enregistrent que sur détection :
#   ./check_surveillance_station.sh 192.0.2.10 -r 168
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_surveillance_station.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5001
https=1
insecure=0
enregistrement=24
exclusion=""
fichier_creds="/etc/centreon/surveillance_station_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Surveillance Station (premier argument)
  -p  Port (défaut 5001)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -r  Heures depuis le dernier enregistrement d'une caméra en marche, WARNING
      (défaut 24 ; vide : ignorer)
  -E  Expression régulière des caméras à ignorer
  -C  Fichier d'identifiants (défaut
      /etc/centreon/surveillance_station_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkr:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        r) enregistrement="$OPTARG" ;;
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
for nombre in port enregistrement delai; do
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
for variable in SYNO_UTILISATEUR SYNO_MOT_DE_PASSE; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Surveillance Station ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

# Le compte est envoyé dans le corps, lu dans la configuration curl
for parametre in "account=${SYNO_UTILISATEUR}" "passwd=${SYNO_MOT_DE_PASSE}"; do
    parametre=${parametre//\\/\\\\}
    printf 'data-urlencode = "%s"\n' "${parametre//\"/\\\"}" >> "$config_curl"
done
appel_json "/webapi/entry.cgi?api=SYNO.API.Auth&version=6&method=login&format=sid" connexion
session=$(jq -r '.data.sid // empty' <<< "$connexion")
if [[ -z "$session" ]]; then
    # Surtout ne pas insister : DSM bloque l'adresse après quelques échecs
    code_syno=$(jq -r '.error.code // "?"' <<< "$connexion")
    case $code_syno in
        400|401) motif="compte ou mot de passe refusé" ;; 402) motif="droit refusé au compte" ;; 403|404) motif="double authentification active sur ce compte" ;;
        407) motif="adresse du poller bloquée par DSM" ;; 408|409|410) motif="mot de passe expiré" ;; *) motif="erreur ${code_syno}" ;;
    esac
    echo "UNKNOWN - ${prefixe} : connexion refusée, ${motif}"
    exit $UNKNOWN
fi
: > "$config_curl"
entete_curl "Cookie: id=${session}"
# Une session laissée ouverte à chaque passage finirait par saturer DSM
fermer() { curl -s --max-time 5 "${options_curl[@]}" -o /dev/null "${base_url}/webapi/entry.cgi?api=SYNO.API.Auth&version=6&method=logout"; rm -f "$config_curl"; }
trap fermer EXIT

appel_json "/webapi/entry.cgi?api=SYNO.SurveillanceStation.Camera&version=9&method=List&limit=0&offset=0" cameras
[[ "$(jq -r '.success' <<< "$cameras")" == "true" ]] || { echo "UNKNOWN - ${prefixe} : liste des caméras refusée (erreur $(jq -r '.error.code // "?"' <<< "$cameras")), privilège Surveillance Station à donner au compte"; exit $UNKNOWN; }
total=0; en_marche=0; arretees=0
while IFS="$SEP" read -r numero nom situation; do
    [[ -z "$numero" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $situation in
        1|5) en_marche=$((en_marche + 1)) ;;
        2|7|11|14) arretees=$((arretees + 1)); continue ;;
        9) signaler $WARNING "${nom} : réglage en cours"; continue ;;
        3) signaler $CRITICAL "${nom} déconnectée"; continue ;;
        6) signaler $CRITICAL "${nom} inaccessible"; continue ;;
        10) signaler $CRITICAL "${nom} : serveur d'enregistrement déconnecté"; continue ;;
        13) signaler $CRITICAL "${nom} : volume d'enregistrement retiré"; continue ;;
        15) signaler $CRITICAL "${nom} déconnectée, historique illisible"; continue ;;
        16) signaler $CRITICAL "${nom} refuse le compte enregistré dans le NAS"; continue ;;
        17|18) signaler $CRITICAL "${nom} : aucun flux vidéo"; continue ;;
        *) signaler $CRITICAL "${nom} indisponible (état ${situation})"; continue ;;
    esac
    [[ -z "$enregistrement" ]] && continue
    appel_json "/webapi/entry.cgi?api=SYNO.SurveillanceStation.Recording&version=6&method=List&limit=1&offset=0&cameraIds=%22${numero}%22" dernier
    [[ "$(jq -r '.success' <<< "$dernier")" == "true" ]] || { signaler $UNKNOWN "${nom} : enregistrements illisibles par ce compte"; continue; }
    # Le nom du fichier porte sa date de début, en millisecondes
    age=$(jq -r '.data.recordings[0].filePath // "" | capture("-(?<ms>[0-9]{13})-") // {ms: ""} | if .ms == "" then "" else (now - (.ms | tonumber) / 1000 | floor | tostring) end' <<< "$dernier" 2>/dev/null)
    if [[ -z "$age" ]]; then signaler $WARNING "${nom} : aucun enregistrement"
    else
        (( age > ${enregistrement%.*} * 3600 )) && signaler $WARNING "${nom} : dernier enregistrement il y a $(duree "$age")"
        mesure "age_enregistrement_${nom}" "$age" s "$((${enregistrement%.*} * 3600))"
    fi
done < <(jq -r '.data.cameras[]? | [(.id | tostring), (.newName // .name // .detailInfo.camName // "caméra \(.id)"), (.status // .camStatus // "" | tostring)] | join("\u001f")' <<< "$cameras")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune caméra visible par ce compte"; exit $UNKNOWN; }
mesure cameras "$total"
mesure cameras_en_marche "$en_marche"
conclure "${en_marche} caméra(s) en marche sur ${total}$( (( arretees > 0 )) && echo ", ${arretees} désactivée(s)")"
