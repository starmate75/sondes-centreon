#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_note_ssllabs.sh
# Description : Suit la note TLS d'un site selon SSL Labs (protocoles,
#               chiffrements, chaîne de certificats, failles connues), sur
#               chacune de ses adresses
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_note_ssllabs.sh <site> [-u <valeur>] [-x <valeur>]
#               [-w <valeur>] [-c <valeur>] [-j <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une analyse dure plus d'une minute : la sonde lit la dernière faite, et en
# lance une nouvelle quand elle est trop vieille. Le premier passage rend donc
# UNKNOWN, le suivant donne la note. Les résultats ne sont pas affichés sur le
# site de SSL Labs.
#
# Un contrôle toutes les heures suffit. Pour un site interne, utiliser
# check_tls_qualite.sh.
#
# Contrôles :
#   - note d'une adresse du site inférieure à -w / -c
#   - T (certificat non reconnu) ou M (nom qui ne correspond pas) → CRITICAL
#   - analyse en cours → UNKNOWN la première fois ; le résultat arrive au
#     passage suivant
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_note_ssllabs.sh www.ssllabs.com
#
#   Exiger la meilleure note :
#   ./check_note_ssllabs.sh www.exemple.com -w A+ -c B
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_note_ssllabs.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
url="https://api.ssllabs.com"
relais=""
note_warning="A"
note_critical="C"
jours=3
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <site> [options]

  <site>  Nom du site, sans https:// (premier argument)
  -u  Adresse de l'API, pour un relais interne (défaut https://api.ssllabs.com)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -w  Note minimale avant WARNING : A+, A, A-, B, C, D, E, F (défaut A)
  -c  Note minimale avant CRITICAL (défaut C)
  -j  Âge maximal de l'analyse réutilisée, en jours (défaut 3)
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "u:x:w:c:j:t:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        w) note_warning="$OPTARG" ;;
        c) note_critical="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Nom du site : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<site> doit être le premier argument)"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="SSL Labs ${hote}"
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

[[ "$hote" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "UNKNOWN - Nom de site invalide : ${hote}"; exit $UNKNOWN; }

# Rang d'une note, de 8 (A+) à 1 (F) ; 0 pour T et M
rang_note() {
    case $1 in A+) echo 8 ;; A) echo 7 ;; A-) echo 6 ;; B) echo 5 ;; C) echo 4 ;; D) echo 3 ;; E) echo 2 ;; F) echo 1 ;; *) echo 0 ;; esac
}
for note in "$note_warning" "$note_critical"; do (( $(rang_note "$note") > 0 )) || { echo "UNKNOWN - Note inconnue : ${note}"; exit $UNKNOWN; }; done
appel_json "/api/v3/analyze?host=${hote}&publish=off&fromCache=on&maxAge=$((${jours%.*} * 24))&all=done" reponse
statut=$(jq -r '.status // ""' <<< "$reponse")
case $statut in
    READY) ;;
    DNS|IN_PROGRESS) echo "UNKNOWN - ${prefixe} : analyse en cours, note au prochain passage"; exit $UNKNOWN ;;
    *) echo "UNKNOWN - ${prefixe} : analyse impossible ($(jq -r '.statusMessage // "sans motif"' <<< "$reponse" | cut -c1-140))"; exit $UNKNOWN ;;
esac
total=0; plus_bas=9; notes=""
while IFS="$SEP" read -r ip note message; do
    [[ -z "$ip" ]] && continue
    total=$((total + 1))
    [[ -z "$note" ]] && { signaler $WARNING "${ip} : pas de note (${message})"; continue; }
    rang=$(rang_note "$note"); (( rang < plus_bas )) && plus_bas=$rang
    [[ " ${notes} " == *" ${note} "* ]] || notes+="${notes:+ }${note}"
    if (( rang < $(rang_note "$note_critical") )); then signaler $CRITICAL "${ip} noté ${note} (minimum ${note_critical})"
    elif (( rang < $(rang_note "$note_warning") )); then signaler $WARNING "${ip} noté ${note} (minimum ${note_warning})"; fi
done < <(jq -r '.endpoints[]? | [.ipAddress, (.grade // ""), (.statusMessage // "")] | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune adresse analysée"; exit $UNKNOWN; }
(( plus_bas == 9 )) && plus_bas=0
perfdata+="'rang_minimal'=${plus_bas};$(rang_note "$note_warning"):;$(rang_note "$note_critical"):;0;8 "
conclure "note ${notes} sur ${total} adresse(s), analyse vieille de $(duree $(($(date +%s) - $(jq -r '.testTime' <<< "$reponse") / 1000)))"
