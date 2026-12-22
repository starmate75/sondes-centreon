#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_tempo_edf.sh
# Description : Annonce la couleur Tempo d'EDF du lendemain (bleu, blanc,
#               rouge) et le nombre de jours rouges restants
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_tempo_edf.sh [-u <valeur>] [-x <valeur>] [-b] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un jour rouge, le kilowattheure en heures pleines coûte environ cinq fois
# celui d'un jour bleu. La couleur du lendemain est connue vers 11 h : de quoi
# décaler lave-linge, recharge de voiture et calculs lourds.
#
# Les heures pleines rouges vont de 6 h à 22 h ; le jour Tempo commence à 6 h.
#
# Contrôles :
#   - jour rouge demain, ou aujourd'hui → WARNING
#   - avec -b, jour blanc → WARNING
#   - couleur du lendemain toujours inconnue après 15 h → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec les jours blancs :
#   ./check_tempo_edf.sh -b
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_tempo_edf.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://www.api-couleur-tempo.fr"
relais=""
blanc=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://www.api-couleur-tempo.fr)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -b  Signaler aussi les jours blancs
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:bt:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        b) blanc=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Tempo EDF"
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

appel_json /api/jourTempo/today jour
appel_json /api/jourTempo/tomorrow lendemain
appel_json /api/stats bilan
code_jour=$(jq -r '.codeJour // 0' <<< "$jour"); code_lendemain=$(jq -r '.codeJour // 0' <<< "$lendemain")
noms=("inconnu" "bleu" "blanc" "rouge")
[[ "$code_jour" =~ ^[0-3]$ && "$code_lendemain" =~ ^[0-3]$ ]] || lecture_ratee
IFS="$SEP" read -r rouges blancs < <(jq -r '[(.joursRougesRestants // ""), (.joursBlancsRestants // "")] | map(tostring) | join("\u001f")' <<< "$bilan")
wait $! || lecture_ratee
for paire in "demain:${code_lendemain}" "aujourd'hui:${code_jour}"; do
    case ${paire#*:} in
        3) signaler $WARNING "jour rouge ${paire%%:*}" ;;
        2) (( blanc == 1 )) && signaler $WARNING "jour blanc ${paire%%:*}" ;;
    esac
done
(( code_jour == 0 )) && signaler $UNKNOWN "couleur du jour inconnue"
(( code_lendemain == 0 && 10#$(date +%H) >= 15 )) && signaler $UNKNOWN "couleur du lendemain toujours pas publiée"
(( ${#problemes[@]} > 0 )) && [[ -n "$rouges" ]] && problemes+=("${rouges} jour(s) rouge(s) restant(s) cette saison")
mesure couleur_jour "$code_jour"
mesure couleur_lendemain "$code_lendemain"
[[ -n "$rouges" ]] && mesure jours_rouges_restants "$rouges"
[[ -n "$blancs" ]] && mesure jours_blancs_restants "$blancs"
conclure "aujourd'hui ${noms[$code_jour]}, demain ${noms[$code_lendemain]}, ${rouges:-?} jour(s) rouge(s) restant(s)"
