#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_asterisk_fraude.sh
# Description : Repère un piratage de ligne en cours sur un Asterisk : appels
#               internationaux simultanés, destinations surtaxées et appels
#               interminables
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_asterisk_fraude.sh [-i <valeur>] [-p <valeur>] [-w <n>]
#               [-c <n>] [-s <valeur>] [-d <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un poste au mot de passe faible sert, la nuit ou le week-end, à appeler en
# boucle des numéros surtaxés à l'étranger. La facture se compte en milliers
# d'euros avant le lundi matin.
#
# Le compte doit appartenir au groupe asterisk.
#
# Contrôles :
#   - Appels vers l'étranger en même temps
#   - Appel vers une destination surtaxée → CRITICAL
#   - Appel plus long que la limite → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   La nuit, un seul appel vers l'étranger suffit :
#   ./check_asterisk_fraude.sh -w 1 -c 2
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_asterisk_fraude]=/usr/lib/nagios/plugins/check_asterisk_fraude.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

indicatif="33"
sortie=""
inter_warn=3
inter_crit=8
suspects="87[08]|88[1238]|979|53|252"
duree_max=180
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Indicatifs nationaux, séparés par des virgules (défaut 33)
  -p  Préfixe de prise de ligne extérieure, par exemple 0
  -w  Appels internationaux simultanés, WARNING (défaut 3)
  -c  Appels internationaux simultanés, CRITICAL (défaut 8)
  -s  Expression régulière des indicatifs surtaxés (défaut : satellites,
      réseaux surtaxés, Cuba, Somalie)
  -d  Minutes au-delà desquelles un appel est anormal, WARNING (défaut 180)
  -E  Expression régulière des numéros à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:p:w:c:s:d:E:t:h" opt; do
    case $opt in
        i) indicatif="$OPTARG" ;;
        p) sortie="$OPTARG" ;;
        w) inter_warn="$OPTARG" ;;
        c) inter_crit="$OPTARG" ;;
        s) suspects="$OPTARG" ;;
        d) duree_max="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in inter_warn inter_crit duree_max delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v asterisk >/dev/null 2>&1 || { echo "UNKNOWN - asterisk introuvable"; exit $UNKNOWN; }

prefixe="Appels suspects"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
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

codes_admis='[0-9]+'
executer brut asterisk -rx "core show channels concise"
if [[ "$brut" == *"Unable to connect"* ]] || grep -q "Unable to connect" "$journal_erreurs"; then signaler $CRITICAL "Asterisk arrêté, ou prise /run/asterisk/asterisk.ctl interdite à $(id -un)"; conclure ""; fi
(( code_retour != 0 )) && { signaler $UNKNOWN "canaux illisibles (code ${code_retour})"; conclure ""; }
declare -A internationaux=()
canaux=0; longs=0; plus_long=0
while IFS="$SEP" read -r canal poste application donnees secondes unique; do
    [[ "$secondes" =~ ^[0-9]+$ ]] || continue
    canaux=$((canaux + 1))
    (( secondes > plus_long )) && plus_long=$secondes
    numero=$poste
    # Le numéro réellement composé suit la technologie : PJSIP/0033…@operateur
    [[ "$application" == "Dial" && "$donnees" =~ /(sip:)?(\+?[0-9]{8,})(@|,|$) ]] && numero=${BASH_REMATCH[2]}
    [[ -n "$exclusion" && "$numero" =~ $exclusion ]] && continue
    if [[ -n "$duree_max" ]] && (( secondes >= ${duree_max%.*} * 60 )); then
        longs=$((longs + 1))
        signaler $WARNING "appel en cours depuis $(duree "$secondes") (${canal}${numero:+, ${numero}})"
    fi
    [[ -n "$sortie" && "$numero" != +* ]] && numero=${numero#"$sortie"}
    [[ "$numero" =~ ^(\+|00)([1-9][0-9]{6,})$ ]] || continue
    composition=${BASH_REMATCH[2]}
    [[ "$composition" =~ ^(${indicatif//,/|}) ]] && continue
    # Un appel relayé occupe deux canaux au même numéro
    [[ -n "${internationaux[${composition}/${unique%%.*}]:-}" ]] && continue
    internationaux[${composition}/${unique%%.*}]=1
    [[ -n "$suspects" && "$composition" =~ ^(${suspects}) ]] && signaler $CRITICAL "appel vers la destination surtaxée +${composition:0:5}… depuis ${canal}"
done < <(awk -F'!' -v s="$SEP" 'NF >= 14 { print $1 s $3 s $6 s $7 s $12 s $NF }' <<< "$brut")
inter=${#internationaux[@]}
comparer "$inter" "$inter_warn" "$inter_crit" "${inter} appel(s) vers l'étranger en même temps"
mesure appels_internationaux "$inter" "" "$inter_warn" "$inter_crit"
mesure canaux "$canaux"
mesure appels_longs "$longs"
mesure plus_long_appel "$plus_long" s
conclure "${canaux} canal/canaux actif(s), ${inter} appel(s) vers l'étranger"
