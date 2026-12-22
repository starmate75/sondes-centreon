#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_jours_feries.sh
# Description : Annonce les jours fériés qui approchent, et les ponts
#               possibles, pour préparer astreintes, sauvegardes et livraisons
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_jours_feries.sh [-u <valeur>] [-x <valeur>]
#               [-z <valeur>] [-w <n>] [-J] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les mises en production du mardi qui suit un lundi férié oublié, les bandes
# de sauvegarde que personne ne change : la sonde rappelle l'échéance à temps.
# Vendredi et mardi fériés donnent un week-end de trois ou quatre jours,
# signalé comme tel.
#
# Contrôles :
#   - jour férié dans -w jours ou moins (défaut 1) → WARNING ; avec -J, le jour
#     même aussi
#   - date du prochain jour férié toujours donnée dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Alsace-Moselle, trois jours avant :
#   ./check_jours_feries.sh -z alsace-moselle -w 3
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_jours_feries.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://calendrier.api.gouv.fr"
relais=""
zone="metropole"
jours_warning=1
jour_meme=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://calendrier.api.gouv.fr)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -z  Zone : metropole, alsace-moselle, guadeloupe, guyane, la-reunion,
      martinique, mayotte… (défaut metropole)
  -w  Prévenir combien de jours avant (défaut 1)
  -J  Rester en WARNING le jour férié lui-même
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

while getopts "u:x:z:w:Jt:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        z) zone="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        J) jour_meme=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Jours fériés"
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

[[ "$zone" =~ ^[a-z-]+$ ]] || { echo "UNKNOWN - Zone invalide : ${zone}"; exit $UNKNOWN; }
appel_json "/jours-feries/${zone}.json" reponse
aujourdhui=$(date -d "$(date +%F)" +%s); prochain=""
noms_jours=(dimanche lundi mardi mercredi jeudi vendredi samedi)
while IFS="$SEP" read -r jour nom; do
    [[ -z "$jour" || "$jour" < "$(date +%F)" ]] && continue
    # Midi évite le décalage d'une heure des changements d'heure
    ecart=$((($(date -d "${jour} 12:00" +%s) - aujourdhui) / 86400))
    (( ecart == 0 && jour_meme == 0 )) && continue
    rang=$(date -d "$jour" +%w); pont=""
    case $rang in 1|5) pont=", week-end de trois jours" ;; 2|4) pont=", pont possible" ;; esac
    prochain="${nom} ${noms_jours[$rang]} $(date -d "$jour" +%d/%m/%Y)${pont}"
    break
done < <(jq -r 'to_entries | sort_by(.key)[] | [.key, .value] | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ -z "$prochain" ]] && { echo "UNKNOWN - ${prefixe} : aucun jour férié à venir dans la réponse"; exit $UNKNOWN; }
(( ecart <= ${jours_warning%.*} )) && signaler $WARNING "$( (( ecart == 0 )) && echo "aujourd'hui" || { (( ecart == 1 )) && echo "demain" || echo "dans ${ecart} j"; }) : ${prochain}"
perfdata+="'jours_avant'=${ecart};$((${jours_warning%.*} + 1)):;;0 "
conclure "prochain dans ${ecart} j : ${prochain}"
