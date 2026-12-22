#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_exposition_shodan.sh
# Description : Montre ce que Shodan voit d'une adresse IP publique : ports
#               ouverts inattendus et failles déduites des versions exposées,
#               sans compte
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_exposition_shodan.sh <ip> [-u <valeur>] [-x <valeur>]
#               [-a <valeur>] [-V] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# C'est la vue de l'attaquant : un port laissé ouvert par une règle provisoire
# finit dans cette base publique en quelques jours. La mise à jour est
# hebdomadaire ; pour un contrôle immédiat, balayer soi-même l'adresse depuis
# l'extérieur.
#
# Les failles sont déduites du numéro de version annoncé : un correctif
# rétroporté par la distribution donne une fausse alerte, d'où un simple
# WARNING.
#
# Contrôles :
#   - port visible hors de la liste -a → CRITICAL
#   - faille supposée → WARNING
#   - adresse inconnue de Shodan → OK : rien d'exposé au dernier passage
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_exposition_shodan.sh 203.0.113.10
#
#   Serveur web :
#   ./check_exposition_shodan.sh 203.0.113.10 -a 80,443
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_exposition_shodan.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://internetdb.shodan.io"
relais=""
autorises=""
sans_failles=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse IP publique à contrôler (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut
      https://internetdb.shodan.io)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -a  Ports attendus, séparés par des virgules, par exemple 80,443 (défaut :
      tous signalés)
  -V  Ne pas signaler les failles supposées
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:a:Vt:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        a) autorises="$OPTARG" ;;
        V) sans_failles=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse IP publique à contrôler : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<ip> doit être le premier argument)"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Exposition ${hote}"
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

[[ "$hote" =~ ^[0-9a-fA-F.:]+$ ]] || { echo "UNKNOWN - Adresse IP invalide : ${hote}"; exit $UNKNOWN; }
appel_json "/${hote}" reponse 404
if [[ "$code_http" == "404" ]]; then
    jq -e '.detail == "No information available"' <<< "$reponse" >/dev/null || { echo "UNKNOWN - ${prefixe} : réponse inattendue (HTTP 404)"; exit $UNKNOWN; }
    mesure ports_visibles 0
    conclure "aucun port visible depuis Internet au dernier passage de Shodan"
fi
inattendus=""; visibles=0
while read -r port; do
    [[ -z "$port" ]] && continue
    visibles=$((visibles + 1))
    [[ ",${autorises// /}," == *",${port},"* ]] || inattendus+="${inattendus:+, }${port}"
done < <(jq -r '.ports[]' <<< "$reponse")
wait $! || lecture_ratee
[[ -n "$inattendus" ]] && signaler $CRITICAL "port(s) inattendu(s) visible(s) depuis Internet : ${inattendus}"
IFS="$SEP" read -r failles exemples < <(jq -r '[(.vulns | length), (.vulns | sort | reverse | .[0:5] | join(", "))] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
(( sans_failles == 0 && failles > 0 )) && signaler $WARNING "${failles} faille(s) supposée(s) d'après les versions annoncées : ${exemples}"
mesure ports_visibles "$visibles"
mesure failles_supposees "$failles"
conclure "${visibles} port(s) visible(s), tous attendus"
