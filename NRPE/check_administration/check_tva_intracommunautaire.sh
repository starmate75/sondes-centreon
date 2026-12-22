#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tva_intracommunautaire.sh
# Description : Vérifie auprès de la Commission européenne (VIES) que le numéro
#               de TVA d'un client ou d'un fournisseur est toujours valide
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_tva_intracommunautaire.sh <numero> [-u <valeur>]
#               [-x <valeur>] [-d <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Facturer sans TVA un client européen dont le numéro n'est plus valide expose
# à payer la taxe à sa place. Certains pays (Allemagne, Espagne) ne renvoient
# pas la dénomination.
#
# Le service de chaque pays s'interrompt souvent : prévoir plusieurs essais
# avant d'alerter, et un contrôle par jour.
#
# Contrôles :
#   - numéro invalide → CRITICAL
#   - dénomination différente de -d → WARNING
#   - service du pays indisponible → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_tva_intracommunautaire.sh FR27552032534
#
#   Avec contrôle du nom :
#   ./check_tva_intracommunautaire.sh FR27552032534 -d DANONE
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_tva_intracommunautaire.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://ec.europa.eu"
relais=""
denomination=""
delai=25

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <numero> [options]

  <numero>  Numéro de TVA intracommunautaire, pays compris (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://ec.europa.eu)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -d  Expression régulière que la dénomination renvoyée doit contenir
  -t  Délai maximum par requête en secondes (défaut 25)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:d:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        d) denomination="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Numéro de TVA intracommunautaire : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<numero> doit être le premier argument)"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="TVA ${hote}"
options_curl=(-L --compressed --max-redirs 3 -A "sonde-supervision")
[[ -n "$relais" ]] && options_curl+=(--proxy "$relais")
etat=$OK
problemes=(); critiques_vus=0
perfdata=""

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
        401|403|429) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), quota de la source épuisé ou accès fermé"; exit $UNKNOWN ;;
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

hote=$(tr -d ' .-' <<< "${hote^^}")
[[ "$hote" =~ ^([A-Z]{2})([0-9A-Z+*]{2,12})$ ]] || { echo "UNKNOWN - Numéro de TVA invalide : ${hote}"; exit $UNKNOWN; }
pays=${BASH_REMATCH[1]}; numero=${BASH_REMATCH[2]}
[[ "$pays" == "GR" ]] && pays="EL"
appel_json "/taxation_customs/vies/rest-api/ms/${pays}/vat/${numero}" reponse
IFS="$SEP" read -r valide motif nom < <(jq -r '[(.isValid | tostring), (.userError // ""), ((.name // "") | gsub("\n"; " "))] | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ "$nom" == "---" ]] && nom=""
case $motif in
    VALID) ;;
    INVALID) signaler $CRITICAL "numéro invalide, ou radié du registre" ;;
    INVALID_INPUT) signaler $UNKNOWN "pays ou format refusé par VIES" ;;
    *) signaler $UNKNOWN "vérification impossible, service du pays ${pays} indisponible (${motif:-sans motif})" ;;
esac
[[ "$motif" == "VALID" && "$valide" != "true" ]] && signaler $CRITICAL "numéro déclaré non valide"
if [[ "$motif" == "VALID" && -n "$denomination" ]]; then
    if [[ -z "$nom" ]]; then signaler $UNKNOWN "dénomination non communiquée par le pays ${pays}"
    elif ! grep -qiE -- "$denomination" <<< "$nom"; then signaler $WARNING "numéro valide mais attribué à ${nom}"; fi
fi
conclure "numéro valide${nom:+, ${nom}}"
