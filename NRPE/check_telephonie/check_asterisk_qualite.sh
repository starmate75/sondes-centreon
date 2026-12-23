#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_asterisk_qualite.sh
# Description : Mesure la qualité audio des appels en cours sur un Asterisk :
#               paquets perdus, gigue et aller-retour
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_asterisk_qualite.sh [-p <n>] [-g <n>] [-r <n>] [-w <n>]
#               [-c <n>] [-a <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une ligne saturée ou une priorité réseau perdue ne coupe rien : les voix se
# hachent, et personne n'ouvre de ticket avant des jours.
#
# Les chiffres viennent des rapports RTCP que s'échangent les deux bouts : la
# perte est jugée dans chaque sens.
#
# Le compte doit appartenir au groupe asterisk.
#
# Contrôles :
#   - Appels dégradés par la perte, la gigue ou l'aller-retour
#   - Appel trop récent ou sans rapport RTCP → non jugé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un softphone mobile ne doit pas alerter seul :
#   ./check_asterisk_qualite.sh -w 3 -E '^mobile-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_asterisk_qualite]=/usr/lib/nagios/plugins/check_asterisk_qualite.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

perte_max=3
gigue_max=40
retour_max=400
deg_warn=1
deg_crit=5
age=20
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Paquets perdus au-delà desquels un appel est dégradé, en % (défaut 3)
  -g  Gigue au-delà de laquelle un appel est dégradé, en ms (défaut 40)
  -r  Aller-retour au-delà duquel un appel est dégradé, en ms (défaut 400)
  -w  Appels dégradés, WARNING (défaut 1)
  -c  Appels dégradés, CRITICAL (défaut 5)
  -a  Secondes d'appel avant de juger (défaut 20)
  -E  Expression régulière des canaux à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:g:r:w:c:a:E:t:h" opt; do
    case $opt in
        p) perte_max="$OPTARG" ;;
        g) gigue_max="$OPTARG" ;;
        r) retour_max="$OPTARG" ;;
        w) deg_warn="$OPTARG" ;;
        c) deg_crit="$OPTARG" ;;
        a) age="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in perte_max gigue_max retour_max deg_warn deg_crit age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v asterisk >/dev/null 2>&1 || { echo "UNKNOWN - asterisk introuvable"; exit $UNKNOWN; }

prefixe="Qualité audio"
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
executer brut asterisk -rx "pjsip show channelstats"
[[ "$brut" == *"Unable to connect"* || -z "$brut" ]] && { signaler $CRITICAL "Asterisk arrêté, ou prise /run/asterisk/asterisk.ctl interdite à $(id -un)"; conclure ""; }
[[ "$brut" == *"No such command"* ]] && { signaler $UNKNOWN "PJSIP absent de cet Asterisk"; conclure ""; }
juges=0; degrades=0; total=0; perte_haute=0; gigue_haute=0; retour_haut=0; details=""
while read -r canal secondes perte_recue gigue_recue perte_emise gigue_emise retour; do
    [[ -z "$canal" ]] && continue
    [[ -n "$exclusion" && "$canal" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( secondes < ${age%.*} )) && continue
    juges=$((juges + 1))
    IFS="$SEP" read -r motifs perte_haute gigue_haute retour_haut < <(awk -v s="$SEP" -v pr="$perte_recue" -v pe="$perte_emise" -v gr="$gigue_recue" -v ge="$gigue_emise" -v r="$retour" \
        -v pm="$perte_max" -v gm="$gigue_max" -v rm="$retour_max" -v ph="$perte_haute" -v gh="$gigue_haute" -v rh="$retour_haut" 'BEGIN {
        if (pm != "" && pr + 0 >= pm + 0) m = m ", " pr " % perdus en réception"
        if (pm != "" && pe + 0 >= pm + 0) m = m ", " pe " % perdus en émission"
        g = (gr + 0 > ge + 0) ? gr : ge; if (gm != "" && g + 0 >= gm + 0) m = m ", gigue de " g " ms"
        if (rm != "" && r + 0 >= rm + 0) m = m ", aller-retour de " r " ms"
        p = (pr + 0 > pe + 0) ? pr : pe
        print substr(m, 3) s (p > ph + 0 ? p : ph) s (g > gh + 0 ? g : gh) s (r + 0 > rh + 0 ? r : rh) }')
    [[ -z "$motifs" ]] && continue
    degrades=$((degrades + 1))
    (( degrades <= 5 )) && details+="${details:+, }${canal} (${motifs})"
done < <(awk '$NF ~ /^[0-9.]+$/ && NF >= 12 && $(NF - 10) ~ /^[0-9]+:[0-9]+:[0-9]+$/ {
    split($(NF - 10), t, ":")
    # Colonnes comptées depuis la fin : le pont, en tête, est souvent vide.
    # Les délais sont en secondes
    printf "%s %d %s %d %s %d %d\n", $(NF - 11), t[1] * 3600 + t[2] * 60 + t[3], $(NF - 6), $(NF - 5) * 1000, $(NF - 2), $(NF - 1) * 1000, $NF * 1000 }' <<< "$brut")
comparer "$degrades" "$deg_warn" "$deg_crit" "${degrades} appel(s) dégradé(s) : ${details}"
mesure appels_juges "$juges"
mesure appels_degrades "$degrades" "" "$deg_warn" "$deg_crit"
mesure perte_maximale "$perte_haute" % "$perte_max"
mesure gigue_maximale "$gigue_haute" ms "$gigue_max"
mesure aller_retour_maximal "$retour_haut" ms "$retour_max"
conclure "${juges} canal/canaux jugé(s) sur ${total}, perte au plus de ${perte_haute} %, gigue de ${gigue_haute} ms"
