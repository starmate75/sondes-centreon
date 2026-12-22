#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prix_electricite.sh
# Description : Suit le prix de gros de l'électricité (bourse européenne, prix
#               du jour pour le lendemain) : pic à venir et heures à prix
#               négatif
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_prix_electricite.sh [-u <valeur>] [-x <valeur>]
#               [-z <valeur>] [-w <n>] [-c <n>] [-n] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Utile à qui paie un tarif indexé (Tempo n'en est pas un), pilote une batterie
# ou des calculs décalables. Les prix du lendemain sont publiés vers 13 h ; la
# sonde regarde de l'heure en cours à la fin de ce qui est connu.
#
# 1 €/MWh vaut 0,1 centime par kWh, hors taxes et acheminement. Données de
# Fraunhofer ISE.
#
# Contrôles :
#   - prix le plus haut à venir ≥ -w / -c (défaut 200 / 400 €/MWh)
#   - avec -n, prix en cours négatif → WARNING : c'est le moment de consommer
#   - aucun prix pour l'heure en cours → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Belgique, avec les prix négatifs :
#   ./check_prix_electricite.sh -z BE -n
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_prix_electricite.sh $ARG1$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

url="https://api.energy-charts.info"
relais=""
zone="FR"
seuil_warning=200
seuil_critical=400
negatif=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de l'API, pour un relais interne (défaut
      https://api.energy-charts.info)
  -x  Relais HTTP de sortie (défaut : variable https_proxy)
  -z  Zone de prix : FR, BE, DE-LU, CH, ES, IT-North… (défaut FR)
  -w  Prix avant WARNING, en €/MWh (défaut 200)
  -c  Prix avant CRITICAL, en €/MWh (défaut 400)
  -n  Signaler en WARNING les prix négatifs en cours
  -t  Délai maximum par requête en secondes (défaut 20)
AIDE
}

while getopts "u:x:z:w:c:nt:h" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        x) relais="$OPTARG" ;;
        z) zone="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) negatif=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

base_url="${url%/}"
prefixe="Prix de l'électricité"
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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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

[[ "$zone" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "UNKNOWN - Zone invalide : ${zone}"; exit $UNKNOWN; }
appel_json "/price?bzn=${zone}&start=$(date +%F)&end=$(date -d tomorrow +%F)" reponse
IFS="$SEP" read -r actuel haut instant_haut bas instant_bas < <(jq -r '(.unix_seconds as $t | .price as $p | [range(0; $t | length) | {t: $t[.], p: $p[.]} | select(.p != null)] | sort_by(.t)) as $tous
    | ([$tous[] | select(.t <= now)] | last) as $courant
    | if $courant == null or (now - $courant.t) > 3600 then ["", "", "", "", ""] else
        ([$tous[] | select(.t >= $courant.t)]) as $avenir | ($avenir | max_by(.p)) as $h | ($avenir | min_by(.p)) as $b
        | [$courant.p, $h.p, $h.t, $b.p, $b.t] end | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
[[ -z "$actuel" ]] && { echo "UNKNOWN - ${prefixe} : aucun prix pour l'heure en cours dans la zone ${zone}"; exit $UNKNOWN; }
comparer "$haut" "$seuil_warning" "$seuil_critical" "pic à ${haut} €/MWh le $(date -d "@${instant_haut}" '+%d/%m à %H h %M')"
(( negatif == 1 )) && [[ "$actuel" == -* ]] && signaler $WARNING "prix négatif en cours : ${actuel} €/MWh"
perfdata+="'prix_actuel'=${actuel};${seuil_warning};${seuil_critical} 'prix_maximal'=${haut};${seuil_warning};${seuil_critical} 'prix_minimal'=${bas} "
conclure "${actuel} €/MWh, au plus ${haut} le $(date -d "@${instant_haut}" '+%d/%m à %H h %M'), au moins ${bas} le $(date -d "@${instant_bas}" '+%d/%m à %H h %M')"
