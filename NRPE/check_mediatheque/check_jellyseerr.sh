#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jellyseerr.sh
# Description : Surveille Seerr (ex-Jellyseerr et Overseerr) : demandes en
#               attente, demandes en échec, liaisons avec Sonarr et Radarr
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_jellyseerr.sh <ip> [-p <n>] [-S] [-k] [-a <n>] [-e <n>]
#               [-i <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une demande approuvée que Sonarr ou Radarr refuse reste « en échec » dans
# Seerr : l'utilisateur attend, l'administrateur ne voit rien.
#
# Contrôles :
#   - Injoignable → CRITICAL
#   - Demande sans réponse depuis plus de -a heures → WARNING
#   - Demandes en échec, transmises mais refusées → WARNING
#   - Redémarrage en attente → WARNING ; ni Sonarr ni Radarr configuré → dit
#     dans la sortie
#
# Fichier d'identifiants (-C, défaut /etc/centreon/jellyseerr_credentials.conf)
# :
#   SEERR_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jellyseerr.sh 192.0.2.10
#
#   Prévenir dès une demande vieille d'un jour :
#   ./check_jellyseerr.sh 192.0.2.10 -a 24
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jellyseerr.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5055
https=0
insecure=0
attente=48
echecs=1
incidents=""
fichier_creds="/etc/centreon/jellyseerr_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Seerr (premier argument)
  -p  Port (défaut 5055)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -a  Âge d'une demande sans réponse en heures, WARNING (défaut 48)
  -e  Demandes en échec, WARNING (défaut 1)
  -i  Incidents ouverts par les utilisateurs, WARNING (défaut : seulement
      comptés)
  -C  Fichier d'identifiants (défaut /etc/centreon/jellyseerr_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ska:e:i:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        a) attente="$OPTARG" ;;
        e) echecs="$OPTARG" ;;
        i) incidents="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port attente echecs incidents delai; do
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
[[ -n "${SEERR_CLE:-}" ]] || { echo "UNKNOWN - SEERR_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Seerr ${hote}"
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

entete_curl "X-Api-Key: ${SEERR_CLE}"

appel_json /api/v1/status statut
IFS="$SEP" read -r version relance nouveaute < <(jq -r '[(.version // ""), (.restartRequired // false), (.updateAvailable // false)] | map(tostring) | join("\u001f")' <<< "$statut")
wait $! || lecture_ratee
[[ -z "$version" ]] && lecture_ratee
[[ "$relance" == "true" ]] && signaler $WARNING "redémarrage en attente"
appel_json /api/v1/request/count compteurs
IFS="$SEP" read -r total en_attente en_cours < <(jq -r '[(.total // 0), (.pending // 0), (.processing // 0)] | map(tostring) | join("\u001f")' <<< "$compteurs")
wait $! || lecture_ratee
if (( en_attente > 0 )) && [[ -n "$attente" ]]; then
    appel_json "/api/v1/request?filter=pending&sort=added&take=100" demandes
    IFS="$SEP" read -r vieilles pire < <(jq -r --argjson s "$((${attente%.*} * 3600))" "$DATES"'[.results[]?.createdAt | age | select(. > $s)] | [length, (max // 0)] | map(tostring) | join("\u001f")' <<< "$demandes")
    wait $! || lecture_ratee
    (( vieilles > 0 )) && signaler $WARNING "${vieilles} demande(s) sans réponse, la plus ancienne depuis $(duree "$pire")"
fi
appel_json "/api/v1/request?filter=failed&take=1" echouees
refusees=$(jq -r '.pageInfo.results // 0' <<< "$echouees")
comparer "$refusees" "$echecs" "" "${refusees} demande(s) en échec, refusée(s) par Sonarr ou Radarr"
appel_json /api/v1/issue/count signales
ouverts=$(jq -r '.open // 0' <<< "$signales")
comparer "$ouverts" "$incidents" "" "${ouverts} incident(s) ouvert(s) par les utilisateurs"
appel_json /api/v1/settings/sonarr liste_sonarr
appel_json /api/v1/settings/radarr liste_radarr
liaisons=$(jq -s 'map(length) | add' <<< "${liste_sonarr}${liste_radarr}")
mesure demandes "$total"
mesure en_attente "$en_attente"
mesure en_echec "$refusees" "" "$echecs"
mesure incidents "$ouverts" "" "$incidents"
conclure "version ${version}, ${total} demande(s) dont ${en_attente} en attente et ${en_cours} en cours$( (( liaisons == 0 )) && echo ", ni Sonarr ni Radarr relié")$([[ "$nouveaute" == "true" ]] && echo ", mise à jour disponible")"
