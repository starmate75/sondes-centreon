#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_plex.sh
# Description : Surveille un serveur Plex : disponibilité, bibliothèques plus
#               analysées, transcodages et mise à jour en attente
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_plex.sh <ip> [-p <n>] [-S] [-k] [-j <n>] [-T <n>] [-m]
#               [-E <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un Plex dont les médias sont sur un partage démonté répond normalement et
# affiche ses jaquettes : seules les nouveautés n'arrivent plus. La date de la
# dernière analyse le montre.
#
# Le jeton se passe d'être renseigné si le poller figure parmi les réseaux
# autorisés sans authentification (Réglages > Réseau).
#
# Contrôles :
#   - Injoignable → CRITICAL ; serveur en maintenance ou en démarrage →
#     CRITICAL
#   - Bibliothèque sans analyse depuis plus de -j jours → WARNING
#   - Aucune bibliothèque visible → WARNING
#   - Transcodages vidéo simultanés
#   - Mise à jour disponible → dite, WARNING avec -m
#
# Fichier d'identifiants (-C, défaut /etc/centreon/plex_credentials.conf ;
# facultatif) :
#   PLEX_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_plex.sh 192.0.2.10
#
#   Bibliothèque de photos analysée à la main :
#   ./check_plex.sh 192.0.2.10 -E '^Photos$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_plex.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=32400
https=0
insecure=0
jours=3
transcodages=4
exiger_maj=0
exclusion=""
fichier_creds="/etc/centreon/plex_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Plex (premier argument)
  -p  Port (défaut 32400)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -j  Jours sans analyse d'une bibliothèque, WARNING (défaut 3)
  -T  Transcodages vidéo simultanés, WARNING (défaut 4)
  -m  Signaler une mise à jour disponible
  -E  Expression régulière des bibliothèques à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/plex_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skj:T:mE:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        j) jours="$OPTARG" ;;
        T) transcodages="$OPTARG" ;;
        m) exiger_maj=1 ;;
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
for nombre in port jours transcodages delai; do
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
prefixe="Plex ${hote}"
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

[[ -n "${PLEX_JETON:-}" ]] && entete_curl "X-Plex-Token: ${PLEX_JETON}"
options_curl+=(-H "Accept: application/json")

appel_json /identity identite
version=$(jq -r '.MediaContainer.version // empty' <<< "$identite")
[[ -z "$version" ]] && lecture_ratee
appel_json /library/sections bibliotheques
total=0
while IFS="$SEP" read -r nom age en_cours; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ "$en_cours" == "true" || "$en_cours" == "1" || -z "$jours" ]] && continue
    if [[ "$age" == "jamais" ]]; then signaler $WARNING "bibliothèque ${nom} jamais analysée"
    elif (( age > ${jours%.*} * 86400 )); then signaler $WARNING "bibliothèque ${nom} sans analyse depuis $(duree "$age")"; fi
done < <(jq -r '.MediaContainer | if . == null then error("forme") else .Directory[]? end | [.title, (if (.scannedAt // 0) > 0 then (now - .scannedAt | floor) else "jamais" end), (.refreshing // false)] | map(tostring) | join("\u001f")' <<< "$bibliotheques")
wait $! || lecture_ratee
(( total == 0 )) && signaler $WARNING "aucune bibliothèque visible"
appel_json /status/sessions seances
IFS="$SEP" read -r lectures transcodages_vus < <(jq -r '.MediaContainer | [(.size // 0), ([.Metadata[]? | select(.TranscodeSession.videoDecision == "transcode")] | length)] | map(tostring) | join("\u001f")' <<< "$seances")
wait $! || lecture_ratee
comparer "$transcodages_vus" "$transcodages" "" "${transcodages_vus} transcodages vidéo simultanés"
appel_json /updater/status maj "403 404"
nouvelle=$(jq -r '.MediaContainer.Release[0]? | select(.state != "installed" and .state != "skipped") | .version // empty' <<< "$maj" 2>/dev/null)
[[ -n "$nouvelle" ]] && (( exiger_maj == 1 )) && signaler $WARNING "version ${nouvelle%%-*} disponible"
mesure bibliotheques "$total"
mesure lectures "$lectures"
mesure transcodages "$transcodages_vus" "" "$transcodages"
conclure "version ${version%%-*}, ${total} bibliothèque(s) à jour, ${lectures} lecture(s) dont ${transcodages_vus} transcodée(s)${nouvelle:+, version ${nouvelle%%-*} disponible}"
