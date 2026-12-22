#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sentry.sh
# Description : Signale les erreurs applicatives nouvelles ou très fréquentes
#               relevées par Sentry, hébergé ou installé chez soi
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sentry.sh <organisation> [-u <valeur>] [-x <valeur>]
#               [-p <valeur>] [-e <valeur>] [-f <n>] [-w <n>] [-c <n>] [-o <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une vague d'erreurs nouvelles juste après une livraison est le signe le plus
# sûr d'une version à retirer. Sentry installé chez soi : -u
# https://sentry.exemple.com.
#
# Contrôles :
#   - erreurs non résolues apparues depuis moins de -f heures (défaut 1) ≥ -w /
#     -c (défaut 1 / 10)
#   - erreur vue plus de -o fois en 24 h (facultatif) → WARNING
#   - seules les cent premières erreurs sont lues
#
# Fichier d'identifiants (-C, défaut /etc/centreon/sentry_credentials.conf) :
# Jeton d'intégration interne, autorisation event:read :
#   SENTRY_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_sentry.sh exemple
#
#   Production d'un projet :
#   ./check_sentry.sh exemple -p boutique -e production -o 500
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_sentry.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://sentry.io"
relais=""
projet=""
environnement=""
fenetre=1
nouvelles_warning=1
nouvelles_critical=10
occurrences=""
fichier_creds="/etc/centreon/sentry_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <organisation> [options]

  <organisation>  Identifiant de l'organisation Sentry (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://sentry.io)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -p  Identifiant court du projet (défaut : tous ceux que voit le jeton)
  -e  Environnement, par exemple production
  -f  Ancienneté maximale d'une erreur nouvelle, en heures (défaut 1)
  -w  Erreurs nouvelles avant WARNING (défaut 1)
  -c  Erreurs nouvelles avant CRITICAL (défaut 10)
  -o  Occurrences d'une même erreur sur 24 h avant WARNING (facultatif)
  -C  Fichier d'identifiants (défaut /etc/centreon/sentry_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:p:e:f:w:c:o:C:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        p) projet="$OPTARG" ;;
        e) environnement="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) nouvelles_warning="$OPTARG" ;;
        c) nouvelles_critical="$OPTARG" ;;
        o) occurrences="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Identifiant de l'organisation Sentry : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<organisation> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in fenetre nouvelles_warning nouvelles_critical occurrences delai; do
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
[[ -n "${SENTRY_JETON:-}" ]] || { echo "UNKNOWN - SENTRY_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

base_url="${url%/}"
prefixe="Sentry ${hote}"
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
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

entete_curl "Authorization: Bearer ${SENTRY_JETON}"

[[ "$hote" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "UNKNOWN - Organisation invalide : ${hote}"; exit $UNKNOWN; }
base_requete="/api/0/organizations/${hote}/issues/?limit=100&statsPeriod=24h${environnement:+&environment=$(jq -rn --arg e "$environnement" '$e | @uri')}"
filtre="is:unresolved level:[error,fatal]${projet:+ project:${projet}}"
appel_json "${base_requete}&sort=new&query=$(jq -rn --arg q "${filtre} firstSeen:-${fenetre%.*}h" '$q | @uri')" recentes
jq -e 'type == "array"' <<< "$recentes" >/dev/null || lecture_ratee
IFS="$SEP" read -r nombre exemples < <(jq -r '[length, ([.[] | .shortId + " " + (.title | .[0:80])] | .[0:3] | join(", "))] | map(tostring) | join("\u001f")' <<< "$recentes")
wait $! || lecture_ratee
comparer "$nombre" "$nouvelles_warning" "$nouvelles_critical" "${nombre} erreur(s) nouvelle(s) en ${fenetre} h : ${exemples}"
appel_json "${base_requete}&sort=freq&query=$(jq -rn --arg q "$filtre" '$q | @uri')" frequentes
IFS="$SEP" read -r ouvertes maximum pire < <(jq -r '[length, ([.[].count | tonumber] | max // 0), (if length > 0 then (max_by(.count | tonumber) | .shortId + " " + (.title | .[0:80])) else "" end)] | map(tostring) | join("\u001f")' <<< "$frequentes")
wait $! || lecture_ratee
[[ -n "$occurrences" ]] && comparer "$maximum" "$occurrences" "" "${pire} : ${maximum} fois en 24 h"
mesure erreurs_nouvelles "$nombre" "" "$nouvelles_warning" "$nouvelles_critical"
mesure erreurs_ouvertes "$ouvertes"
mesure occurrences_maximum "$maximum" "" "$occurrences"
conclure "aucune vague d'erreurs, ${ouvertes} erreur(s) ouverte(s) vue(s) en 24 h$( (( maximum > 0 )) && echo ", la plus fréquente ${maximum} fois")"
