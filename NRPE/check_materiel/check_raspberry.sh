#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_raspberry.sh
# Description : Surveille un Raspberry Pi : sous-tension, bridage et
#               température, d'après le micrologiciel
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_raspberry.sh [-w <n>] [-c <n>] [-P] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une alimentation trop faible explique la plupart des cartes SD corrompues et
# des redémarrages inexpliqués. Le micrologiciel le voit et le retient jusqu'au
# prochain démarrage ; Linux n'affiche qu'un éclair à l'écran, que personne ne
# regarde.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte du groupe video
#
# Contrôles :
#   - sous-tension en ce moment → CRITICAL ; déjà survenue depuis le démarrage
#     → WARNING, sauf avec -P
#   - bridage ou fréquence plafonnée en ce moment → WARNING
#   - température ≥ -w / -c °C (défaut 70 / 80)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Boîtier sans ventilateur :
#   ./check_raspberry.sh -w 75 -c 84 -P
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_raspberry]=/usr/bin/sudo /usr/lib/nagios/plugins/check_raspberry.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=70
seuil_critical=80
passe_ok=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Température avant WARNING, en °C (défaut 70)
  -c  Température avant CRITICAL, en °C (défaut 80)
  -P  Ignorer les incidents passés, ne juger que l'instant
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:Pt:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        P) passe_ok=1 ;;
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
for outil in vcgencmd timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Raspberry Pi"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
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

exiger_root
executer releve vcgencmd get_throttled
bits=$(sed -nE 's/^throttled=(0x[0-9a-fA-F]+)$/\1/p' <<< "$releve")
[[ -n "$bits" ]] || { echo "UNKNOWN - ${prefixe} : réponse inattendue (${releve:0:80})"; exit $UNKNOWN; }
bits=$((bits))
executer chaleur vcgencmd measure_temp
chaleur=$(tr -cd '0-9.' <<< "$chaleur")
[[ -n "$chaleur" ]] || { echo "UNKNOWN - ${prefixe} : température illisible"; exit $UNKNOWN; }
# Bits 0 à 3 : en ce moment ; bits 16 à 19 : depuis le démarrage
(( bits & 0x1 )) && signaler $CRITICAL "sous-tension en ce moment : alimentation ou câble à changer"
(( bits & 0x4 )) && signaler $WARNING "processeur bridé en ce moment"
(( bits & 0x2 && !(bits & 0x4) )) && signaler $WARNING "fréquence plafonnée en ce moment"
(( bits & 0x8 )) && signaler $WARNING "limite de température douce atteinte"
if (( passe_ok == 0 )); then
    (( bits & 0x10000 && !(bits & 0x1) )) && signaler $WARNING "sous-tension survenue depuis le démarrage"
    (( bits & 0x40000 && !(bits & 0x4) )) && signaler $WARNING "processeur bridé depuis le démarrage"
fi
comparer "$chaleur" "$seuil_warning" "$seuil_critical" "${chaleur} °C"
modele=$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0')
volts=$(timeout "$delai" vcgencmd measure_volts core 2>/dev/null | tr -cd '0-9.')
mesure temperature "$chaleur" "" "$seuil_warning" "$seuil_critical"
[[ -n "$volts" ]] && mesure tension_coeur "$volts" "V"
mesure sous_tension "$(( (bits & 0x1) | ((bits >> 16) & 0x1) ))" "" 1
conclure "${modele:-Raspberry Pi}, ${chaleur} °C, alimentation correcte depuis le démarrage"
