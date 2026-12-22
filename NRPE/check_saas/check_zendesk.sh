#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zendesk.sh
# Description : Suit la file d'attente d'un support Zendesk : tickets nouveaux
#               sans réponse, tickets urgents ouverts
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zendesk.sh <site> [-x <valeur>] [-a <n>] [-w <n>]
#               [-c <n>] [-U <n>] [-g <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un ticket à l'état « nouveau » n'a été ouvert par personne : règle de
# répartition cassée, formulaire vers un groupe supprimé. L'âge se compte en
# heures pleines, nuits comprises : à combiner avec une plage horaire Centreon.
#
# Contrôles :
#   - tickets nouveaux vieux de plus de -a heures (défaut 4) ≥ -w / -c (défaut
#     1 / 10)
#   - tickets urgents non résolus ≥ -U (facultatif) → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/zendesk_credentials.conf) :
#   ZENDESK_COMPTE="supervision@exemple.com"
# Jeton d'API :
#   ZENDESK_JETON="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_zendesk.sh exemple.zendesk.com
#
#   Un groupe, deux heures au plus :
#   ./check_zendesk.sh exemple.zendesk.com -g Support -a 2 -U 1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_zendesk.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
relais=""
age=4
retard_warning=1
retard_critical=10
urgents=""
groupe=""
fichier_creds="/etc/centreon/zendesk_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Site Zendesk, par exemple exemple.zendesk.com (premier argument)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -a  Âge d'un ticket nouveau avant de le compter en retard, en heures (défaut
      4)
  -w  Tickets en retard avant WARNING (défaut 1)
  -c  Tickets en retard avant CRITICAL (défaut 10)
  -U  Tickets urgents non résolus avant CRITICAL (facultatif)
  -g  Nom du groupe d'agents (défaut : tous)
  -C  Fichier d'identifiants (défaut /etc/centreon/zendesk_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "x:a:w:c:U:g:C:t:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        a) age="$OPTARG" ;;
        w) retard_warning="$OPTARG" ;;
        c) retard_critical="$OPTARG" ;;
        U) urgents="$OPTARG" ;;
        g) groupe="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Site Zendesk : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<site> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in age retard_warning retard_critical urgents delai; do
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
for variable in ZENDESK_COMPTE ZENDESK_JETON; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

prefixe="Zendesk ${hote}"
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

compte_curl "${ZENDESK_COMPTE}/token" "$ZENDESK_JETON"

base_url="https://${hote#http*://}"; base_url=${base_url%/}
[[ "$hote" == http://* ]] && base_url=${hote%/}

# Range dans la variable $2 le nombre de tickets qui répondent à la recherche $1
compter() {
    local reponse_compte
    appel_json "/api/v2/search/count.json?query=$(jq -rn --arg q "type:ticket $1${groupe:+ group:\"${groupe}\"}" '$q | @uri')" reponse_compte
    printf -v "$2" '%s' "$(jq -r '.count // empty' <<< "$reponse_compte")"
    [[ "${!2}" =~ ^[0-9]+$ ]] || lecture_ratee
}
compter "status:new created<${age%.*}hours" retard
compter "status<solved" ouverts
compter "status<solved priority:urgent" prioritaires
comparer "$retard" "$retard_warning" "$retard_critical" "${retard} ticket(s) nouveau(x) sans réponse depuis plus de ${age} h"
[[ -n "$urgents" ]] && comparer "$prioritaires" "" "$urgents" "${prioritaires} ticket(s) urgent(s) non résolu(s)"
mesure tickets_en_retard "$retard" "" "$retard_warning" "$retard_critical"
mesure tickets_ouverts "$ouverts"
mesure tickets_urgents "$prioritaires" "" "" "$urgents"
conclure "${ouverts} ticket(s) ouvert(s), ${prioritaires} urgent(s), aucun retard"
