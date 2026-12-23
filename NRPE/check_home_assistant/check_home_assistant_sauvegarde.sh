#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_home_assistant_sauvegarde.sh
# Description : Contrôle les sauvegardes automatiques de Home Assistant : âge
#               de la dernière réussie, échec de la dernière tentative,
#               planification
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_home_assistant_sauvegarde.sh <ip> [-p <n>] [-S] [-k]
#               [-w <n>] [-c <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les sauvegardes intégrées s'arrêtent sans bruit quand leur destination n'est
# plus accessible : un NAS renommé suffit. Home Assistant publie heureusement
# l'heure de la dernière réussie. Il faut la version 2025.5 ou plus récente.
#
# Contrôles :
#   - Dernière sauvegarde automatique réussie trop ancienne → WARNING ou
#     CRITICAL ; aucune → CRITICAL
#   - Tentative plus récente que la dernière réussie → WARNING : elle a échoué
#   - Aucune sauvegarde planifiée → WARNING
#
# Fichier d'identifiants (-C, défaut
# /etc/centreon/home_assistant_credentials.conf) :
#   HASS_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_home_assistant_sauvegarde.sh 192.0.2.10
#
#   Sauvegarde hebdomadaire :
#   ./check_home_assistant_sauvegarde.sh 192.0.2.10 -w 192 -c 360
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_home_assistant_sauvegarde.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8123
https=0
insecure=0
age_warn=30
age_crit=72
fichier_creds="/etc/centreon/home_assistant_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Sauvegarde Home Assistant (premier argument)
  -p  Port (défaut 8123)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Âge de la dernière sauvegarde réussie en heures, WARNING (défaut 30)
  -c  Âge de la dernière sauvegarde réussie en heures, CRITICAL (défaut 72)
  -C  Fichier d'identifiants (défaut
      /etc/centreon/home_assistant_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) age_warn="$OPTARG" ;;
        c) age_crit="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age_warn age_crit delai; do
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
[[ -n "${HASS_JETON:-}" ]] || { echo "UNKNOWN - HASS_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Sauvegarde Home Assistant ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Quotient de $1 par $2, à une décimale
diviser() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", a / b }'
}

# Fonction jq : âge d'une date ISO 8601, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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

entete_curl "Authorization: Bearer ${HASS_JETON}"

# Rend l'âge en secondes d'un horodatage publié par l'intégration de sauvegarde
lire_date() {
    local contenu_date
    appel_json "/api/states/sensor.backup_$2" contenu_date "404"
    [[ "$code_http" == "404" ]] && { echo "UNKNOWN - ${prefixe} : capteurs de sauvegarde absents (Home Assistant antérieur à 2025.5, ou intégration Backup inactive)"; exit $UNKNOWN; }
    printf -v "$1" '%s' "$(jq -r "$DATES"'.state | if test("^[0-9]{4}-") then (age | tostring) else . end' <<< "$contenu_date")"
}
lire_date reussie last_successful_automatic_backup
lire_date tentee last_attempted_automatic_backup
lire_date prochaine next_scheduled_automatic_backup
appel_json /api/states/sensor.backup_backup_manager_state gestionnaire "404"
occupation=$(jq -r '.state // ""' <<< "$gestionnaire")
[[ "$reussie" == "unavailable" || "$prochaine" == "unavailable" ]] && { echo "UNKNOWN - ${prefixe} : intégration de sauvegarde indisponible"; exit $UNKNOWN; }
[[ "$prochaine" =~ ^-?[0-9]+$ ]] || signaler $WARNING "aucune sauvegarde automatique planifiée"
if [[ "$reussie" =~ ^-?[0-9]+$ ]]; then
    comparer "$(diviser "$reussie" 3600)" "$age_warn" "$age_crit" "dernière sauvegarde réussie il y a $(duree "$reussie")"
    mesure age_sauvegarde "$reussie" s "${age_warn:+$(LC_ALL=C awk -v h="$age_warn" 'BEGIN { print h * 3600 }')}" "${age_crit:+$(LC_ALL=C awk -v h="$age_crit" 'BEGIN { print h * 3600 }')}"
    texte="dernière sauvegarde réussie il y a $(duree "$reussie")"
else signaler $CRITICAL "aucune sauvegarde automatique réussie"; fi
# Une sauvegarde en cours porte une tentative plus récente sans être en échec
if [[ "$tentee" =~ ^-?[0-9]+$ && "$occupation" == "idle" ]]; then
    if [[ ! "$reussie" =~ ^-?[0-9]+$ ]] || (( tentee < reussie - 5 )); then signaler $WARNING "dernière tentative en échec, il y a $(duree "$tentee")"; fi
fi
conclure "${texte:-}$([[ "$prochaine" =~ ^-[0-9]+$ ]] && echo ", prochaine dans $(duree "${prochaine#-}")")$([[ "$occupation" == "create_backup" ]] && echo ", une en cours")"
