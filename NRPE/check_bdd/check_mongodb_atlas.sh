#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mongodb_atlas.sh
# Description : Remonte l'état des grappes MongoDB Atlas d'un projet et les
#               alertes ouvertes dans la console
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_mongodb_atlas.sh <projet> [-u <valeur>] [-x <valeur>]
#               [-g <valeur>] [-A] [-P] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Atlas gère les serveurs, pas les conséquences : disque presque plein, trop de
# connexions, réplication en retard. Ses alertes partent par courriel au
# propriétaire du projet.
#
# Contrôles :
#   - grappe en réparation → CRITICAL ; en pause → WARNING, sauf avec -P
#   - grappe en cours de modification : signalée dans la sortie
#   - alerte ouverte dans Atlas → WARNING ; hôte arrêté ou plus de primaire →
#     CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/atlas_credentials.conf) :
#   ATLAS_CLE_PUBLIQUE="xxxxxxxx"
# Clé d'API du projet, rôle Project Read Only ; adresse du poller à autoriser :
#   ATLAS_CLE_PRIVEE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_mongodb_atlas.sh 0123456789abcdef01234567
#
#   Une grappe :
#   ./check_mongodb_atlas.sh 0123456789abcdef01234567 -g '^production$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_mongodb_atlas.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://cloud.mongodb.com"
relais=""
grappes=""
sans_alertes=0
pause_admise=0
fichier_creds="/etc/centreon/atlas_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <projet> [options]

  <projet>  Identifiant du projet Atlas, 24 caractères hexadécimaux (premier
        argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://cloud.mongodb.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -g  Expression régulière des grappes suivies (défaut : toutes)
  -A  Ne pas lire les alertes du projet
  -P  Ne pas signaler les grappes en pause
  -C  Fichier d'identifiants (défaut /etc/centreon/atlas_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:g:APC:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        g) grappes="$OPTARG" ;;
        A) sans_alertes=1 ;;
        P) pause_admise=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Identifiant du projet Atlas : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<projet> doit être le premier argument)"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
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
for variable in ATLAS_CLE_PUBLIQUE ATLAS_CLE_PRIVEE; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="MongoDB Atlas ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonctions jq : date ISO en secondes, puis âge de cette date. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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
        echo "UNKNOWN - ${prefixe} : source injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $UNKNOWN
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    # Une page d'erreur HTML n'apprend rien : seul son titre est gardé
    if [[ "$contenu_appel" == *"<html"* ]]; then contenu_appel=$(tr '\n' ' ' <<< "$contenu_appel" | sed -n 's:.*<title>\([^<]*\)</title>.*:\1:p'); fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants ou quota à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, argument ou droits à vérifier"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $UNKNOWN ;;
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

compte_curl "$ATLAS_CLE_PUBLIQUE" "$ATLAS_CLE_PRIVEE"
options_curl+=(--digest -H "Accept: application/vnd.atlas.2023-02-01+json")

[[ "$hote" =~ ^[0-9a-f]{24}$ ]] || { echo "UNKNOWN - Identifiant de projet invalide : ${hote}"; exit $UNKNOWN; }
prefixe="MongoDB Atlas"
appel_json "/api/atlas/v2/groups/${hote}/clusters?itemsPerPage=500" reponse
total=0; modifiees=0
while IFS="$SEP" read -r nom statut pause; do
    [[ -z "$nom" ]] && continue
    [[ -n "$grappes" && ! "$nom" =~ $grappes ]] && continue
    total=$((total + 1))
    [[ "$pause" == "true" ]] && { (( pause_admise == 0 )) && signaler $WARNING "grappe ${nom} en pause"; continue; }
    case $statut in
        IDLE) ;;
        REPAIRING) signaler $CRITICAL "grappe ${nom} en réparation" ;;
        *) modifiees=$((modifiees + 1)) ;;
    esac
done < <(jq -r '.results[] | [.name, .stateName, (.paused // false)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune grappe${grappes:+ ne correspond à ${grappes}}"; exit $UNKNOWN; }
alertes=0
if (( sans_alertes == 0 )); then
    appel_json "/api/atlas/v2/groups/${hote}/alerts?status=OPEN&itemsPerPage=500" ouvertes
    while IFS="$SEP" read -r genre cible age; do
        [[ -z "$genre" ]] && continue
        [[ -n "$grappes" && -n "$cible" && ! "$cible" =~ $grappes ]] && continue
        alertes=$((alertes + 1)); gravite=$WARNING
        case $genre in HOST_DOWN|NO_PRIMARY|CLUSTER_MONGOS_IS_MISSING) gravite=$CRITICAL ;; esac
        signaler $gravite "alerte ${genre}${cible:+ sur ${cible}}, ouverte depuis $(duree "$age")"
    done < <(jq -r "$DATES"'.results[] | [(.eventTypeName + (if .metricName then " " + .metricName else "" end)), (.clusterName // .replicaSetName // ""), (.created | age)] | map(tostring) | join("\u001f")' <<< "$ouvertes")
    wait $! || lecture_ratee
fi
mesure grappes "$total"
mesure alertes_ouvertes "$alertes" "" 1
conclure "${total} grappe(s) en service$( (( modifiees > 0 )) && echo ", ${modifiees} en cours de modification"), aucune alerte ouverte"
