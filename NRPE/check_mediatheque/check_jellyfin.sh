#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jellyfin.sh
# Description : Surveille un serveur Jellyfin : tâches planifiées en échec,
#               place disque, transcodages, extensions et redémarrage en
#               attente
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_jellyfin.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-T <n>] [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le cache de transcodage est plein, Jellyfin répond toujours mais chaque
# lecture s'arrête au bout de quelques secondes. L'analyse de la médiathèque,
# elle, échoue en silence si un partage n'est plus monté.
#
# Clé d'API : Tableau de bord > Clés d'API.
#
# Contrôles :
#   - Injoignable ou base illisible → CRITICAL
#   - Tâche planifiée dont la dernière exécution a échoué → WARNING
#   - Disques des données, du cache et des médiathèques (Jellyfin 10.11 et
#     suivants)
#   - Transcodages vidéo simultanés
#   - Extension en erreur, redémarrage en attente → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/jellyfin_credentials.conf) :
#   JELLYFIN_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_jellyfin.sh 192.0.2.10
#
#   Petit serveur, sans accélération matérielle :
#   ./check_jellyfin.sh 192.0.2.10 -T 1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jellyfin.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8096
https=0
insecure=0
disque_warn=90
disque_crit=97
transcodages=4
exclusion=""
fichier_creds="/etc/centreon/jellyfin_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Jellyfin (premier argument)
  -p  Port (défaut 8096)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Disque le plus rempli en %, WARNING (défaut 90)
  -c  Disque le plus rempli en %, CRITICAL (défaut 97)
  -T  Transcodages vidéo simultanés, WARNING (défaut 4)
  -E  Expression régulière des tâches planifiées à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/jellyfin_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:T:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) disque_warn="$OPTARG" ;;
        c) disque_crit="$OPTARG" ;;
        T) transcodages="$OPTARG" ;;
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
for nombre in port disque_warn disque_crit transcodages delai; do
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
[[ -n "${JELLYFIN_CLE:-}" ]] || { echo "UNKNOWN - JELLYFIN_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Jellyfin ${hote}"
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

entete_curl "Authorization: MediaBrowser Token=\"${JELLYFIN_CLE}\""

appel /health sante "503"
[[ "$sante" == *Healthy* ]] || { echo "CRITICAL - ${prefixe} : le serveur se dit en mauvaise santé (${sante:0:80})"; exit $CRITICAL; }
appel_json /System/Info infos
IFS="$SEP" read -r version relance nouveaute < <(jq -r '[(.Version // ""), (.HasPendingRestart // false), (.HasUpdateAvailable // false)] | map(tostring) | join("\u001f")' <<< "$infos")
wait $! || lecture_ratee
[[ -z "$version" ]] && lecture_ratee
[[ "$relance" == "true" ]] && signaler $WARNING "redémarrage en attente"
appel_json /ScheduledTasks taches
while IFS="$SEP" read -r nom resultat age message; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    signaler $WARNING "tâche « ${nom} » en échec il y a $(duree "$age")${message:+ (${message:0:80})}"
done < <(jq -r "$DATES"'if type != "array" then error("forme") else .[] end | select(.LastExecutionResult.Status == "Failed") | [.Name, .LastExecutionResult.Status, (.LastExecutionResult.EndTimeUtc // "1970-01-01T00:00:00Z" | age), (.LastExecutionResult.ErrorMessage // "" | gsub("[\n\r\t]"; " "))] | map(tostring) | join("\u001f")' <<< "$taches")
wait $! || lecture_ratee
appel_json /Sessions seances
IFS="$SEP" read -r lectures transcodages_vus < <(jq -r '[.[] | select(.NowPlayingItem != null)] | [length, ([.[] | select(.TranscodingInfo != null and .TranscodingInfo.IsVideoDirect == false)] | length)] | map(tostring) | join("\u001f")' <<< "$seances")
wait $! || lecture_ratee
comparer "$transcodages_vus" "$transcodages" "" "${transcodages_vus} transcodages vidéo simultanés"
appel_json /Plugins extensions
while IFS="$SEP" read -r nom situation; do
    [[ -n "$nom" ]] && signaler $WARNING "extension ${nom} en erreur (${situation})"
done < <(jq -r '.[] | select(.Status == "Malfunctioned" or .Status == "NotSupported") | [.Name, .Status] | join("\u001f")' <<< "$extensions")
wait $! || lecture_ratee
appel_json /Items/Counts contenu
IFS="$SEP" read -r films series < <(jq -r '[(.MovieCount // 0), (.SeriesCount // 0)] | map(tostring) | join("\u001f")' <<< "$contenu")
wait $! || lecture_ratee
disque=""
appel /System/Info/Storage place "404"
if [[ "$code_http" == "200" ]]; then
    # Un même disque revient pour chaque dossier : seul le plus rempli compte
    IFS="$SEP" read -r disque chemin < <(jq -r '[(.ProgramDataFolder, .CacheFolder, .TranscodingTempFolder, .LogFolder, .InternalMetadataFolder, (.Libraries[]?.Folders[]?)) | select(. != null and (.FreeSpace // -1) >= 0 and (.UsedSpace // -1) >= 0 and (.FreeSpace + .UsedSpace) > 0) | {p: (.UsedSpace * 1000 / (.FreeSpace + .UsedSpace) | round / 10), c: .Path}] | max_by(.p) // {p: "", c: ""} | [.p, .c] | map(tostring) | join("\u001f")' <<< "$place")
    wait $! || lecture_ratee
    if [[ -n "$disque" ]]; then
        comparer "$disque" "$disque_warn" "$disque_crit" "disque de ${chemin} à ${disque} %"
        mesure disque "$disque" % "$disque_warn" "$disque_crit"
    fi
fi
mesure lectures "$lectures"
mesure transcodages "$transcodages_vus" "" "$transcodages"
mesure films "$films"
mesure series "$series"
conclure "version ${version}, ${films} film(s), ${series} série(s), ${lectures} lecture(s) dont ${transcodages_vus} transcodée(s)${disque:+, disque à ${disque} %}$([[ "$nouveaute" == "true" ]] && echo ", mise à jour disponible")"
