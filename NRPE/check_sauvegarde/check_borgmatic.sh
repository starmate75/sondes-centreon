#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_borgmatic.sh
# Description : Contrôle chaque dépôt déclaré dans borgmatic : âge de la
#               dernière archive, taille et dépôt injoignable
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_borgmatic.sh [-f <valeur>] [-w <n>] [-c <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# borgmatic peut écrire dans plusieurs dépôts à la suite : un disque local et
# un serveur distant. Si le second refuse la clé, le premier est à jour, et la
# dernière sauvegarde « réussie » ne vaut que pour lui. La sonde passe par
# borgmatic, donc sans répéter ni mots de passe ni adresses ; un dépôt Borg
# isolé se suit avec check_borg.sh.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - dernière archive d'un dépôt plus vieille que -w / -c heures (défaut 26 /
#     50), ou aucune → CRITICAL
#   - configuration refusée ou dépôt injoignable → CRITICAL, avec le message
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Configuration séparée pour les bases :
#   ./check_borgmatic.sh -f /etc/borgmatic.d/bases.yaml -t 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_borgmatic]=/usr/bin/sudo /usr/lib/nagios/plugins/check_borgmatic.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

configuration=""
seuil_warning=26
seuil_critical=50
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier ou répertoire de configuration (défaut : ceux de borgmatic)
  -w  Âge de la dernière archive avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière archive avant CRITICAL, en heures (défaut 50)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:w:c:t:h" opt; do
    case $opt in
        f) configuration="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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
for outil in borgmatic jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="borgmatic"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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

exiger_root
options=(); [[ -n "$configuration" ]] && options+=(--config "$configuration")
codes_admis="[0-9]+"; executer brut borgmatic "${options[@]}" list --last 1 --json
jq -e 'type == "array"' <<< "$brut" >/dev/null 2>&1 || {
    motif=$(cat "$journal_erreurs" <(printf '%s\n' "$brut") | grep -vE '^ *$|^summary:|Need some help|^\[|An error occurred|Error running actions' | head -n 1 | cut -c1-160)
    signaler $CRITICAL "borgmatic en échec : ${motif:-aucun message}"; conclure ""; }
total=0; doyen=0; maintenant=$(date +%s)
while IFS="$SEP" read -r nom derniere; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    [[ -n "$derniere" ]] || { signaler $CRITICAL "${nom} : aucune archive"; continue; }
    age_h=$(( (maintenant - $(date -d "$derniere" +%s)) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernière archive il y a $(duree $((age_h * 3600)))"
done < <(jq -r '.[] | [((.repository.label // "") | if . == "" then null else . end) // .repository.location, ([.archives[]? | .start // .time] | max // "")] | map(tostring) | join("\u001f")' <<< "$brut")
wait $! || lecture_ratee
(( code_retour != 0 )) && signaler $CRITICAL "un dépôt n'a pas répondu : $(grep -iE 'error|refused|denied|not exist' "$journal_erreurs" | head -n 1 | cut -c1-140)"
(( total > 0 )) || { signaler $CRITICAL "aucun dépôt"; conclure ""; }
mesure depots "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
conclure "${total} dépôt(s), archive la plus ancienne de ${doyen} h"
