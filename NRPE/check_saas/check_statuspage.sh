#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_statuspage.sh
# Description : Lit la page d'état publique d'un fournisseur au format
#               Statuspage (GitHub, Cloudflare, Discord, Atlassian, Scaleway,
#               OpenAI…) et n'alerte que sur les composants utilisés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_statuspage.sh <page> [-x <valeur>] [-c <valeur>]
#               [-i <valeur>] [-m] [-L] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Savoir en une minute que la panne vient du fournisseur évite de chercher une
# heure chez soi. Des milliers de services publient leur état dans ce format,
# que reprennent aussi incident.io et d'autres outils.
#
# Une grande page a presque toujours un composant en défaut quelque part :
# choisir les siens avec -c, après les avoir listés avec -L.
#
# Contrôles :
#   - composant en panne majeure (major_outage) → CRITICAL
#   - composant dégradé ou en panne partielle → WARNING
#   - incident ouvert, si aucun composant n'est choisi : même gravité que celle
#     annoncée par la page
#   - page injoignable → UNKNOWN : elle ne dit rien du service lui-même
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_statuspage.sh www.githubstatus.com
#
#   Voir les composants :
#   ./check_statuspage.sh www.cloudflarestatus.com -L
#
#   Deux composants de GitHub :
#   ./check_statuspage.sh www.githubstatus.com -c '^(Git Operations|Actions)$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_statuspage.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
relais=""
composants=""
ignores=""
maintenance=0
liste=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <page> [options]

  <page>  Page d'état, par exemple www.githubstatus.com (premier argument)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -c  Expression régulière des composants utilisés (défaut : tous)
  -i  Expression régulière des composants à ignorer
  -m  Signaler en WARNING les maintenances en cours
  -L  Afficher les composants de la page et sortir
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "x:c:i:mLt:h" opt; do
    case $opt in
        x) relais="$OPTARG" ;;
        c) composants="$OPTARG" ;;
        i) ignores="$OPTARG" ;;
        m) maintenance=1 ;;
        L) liste=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Page d'état : argument manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (<page> doit être le premier argument)"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="État ${hote}"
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

page=${hote#http*://}
base_url="https://${page%%/*}"
[[ "$hote" == http://* ]] && base_url="http://${page%%/*}"
appel_json '/api/v2/summary.json' resume
if (( liste == 1 )); then
    jq -r '(.components | map({key: .id, value: .name}) | from_entries) as $noms | .components[] | (if .group_id then ($noms[.group_id] // "?") + " / " else "" end) + .name + " : " + .status' <<< "$resume" | sort
    exit $OK
fi
prefixe="État $(jq -r '.page.name // "?"' <<< "$resume")"
total=0; en_defaut=0; maintenances=0
while IFS="$SEP" read -r nom statut; do
    [[ -z "$nom" ]] && continue
    [[ -n "$composants" && ! "$nom" =~ $composants ]] && continue
    [[ -n "$ignores" && "$nom" =~ $ignores ]] && continue
    total=$((total + 1))
    case $statut in
        operational) ;;
        under_maintenance) maintenances=$((maintenances + 1)); (( maintenance == 1 )) && signaler $WARNING "${nom} en maintenance" ;;
        major_outage|full_outage) en_defaut=$((en_defaut + 1)); signaler $CRITICAL "${nom} en panne" ;;
        partial_outage) en_defaut=$((en_defaut + 1)); signaler $WARNING "${nom} en panne partielle" ;;
        degraded_performance) en_defaut=$((en_defaut + 1)); signaler $WARNING "${nom} dégradé" ;;
        *) en_defaut=$((en_defaut + 1)); signaler $WARNING "${nom} : ${statut}" ;;
    esac
done < <(jq -r '.components[] | select(.group != true) | [.name, .status] | join("\u001f")' <<< "$resume")
wait $! || lecture_ratee
(( total == 0 )) && [[ -n "$composants" ]] && { echo "UNKNOWN - ${prefixe} : aucun composant ne correspond à ${composants} (liste : -L)"; exit $UNKNOWN; }
incidents=0
while IFS="$SEP" read -r titre gravite; do
    [[ -z "$titre" ]] && continue
    incidents=$((incidents + 1))
    # Avec une sélection, seul l'état des composants compte : l'incident peut en viser d'autres
    [[ -n "$composants" || -n "$ignores" ]] && continue
    case $gravite in
        critical|major) signaler $CRITICAL "incident : ${titre}" ;;
        none|maintenance) ;;
        *) signaler $WARNING "incident : ${titre}" ;;
    esac
done < <(jq -r '(.incidents // [])[] | select(.status != "resolved" and .status != "postmortem") | [(.name | .[0:120]), (.impact // "minor")] | join("\u001f")' <<< "$resume")
wait $! || lecture_ratee
mesure composants "$total"
mesure composants_en_defaut "$en_defaut" "" 1
mesure incidents_ouverts "$incidents"
conclure "${total} composant(s) en service$( (( incidents > 0 )) && echo ", ${incidents} incident(s) ouvert(s) sur la page")$( (( maintenances > 0 )) && echo ", ${maintenances} en maintenance")"
