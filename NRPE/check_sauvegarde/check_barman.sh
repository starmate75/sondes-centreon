#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_barman.sh
# Description : Contrôle les sauvegardes PostgreSQL faites par Barman :
#               vérifications en échec, dernière sauvegarde de base et
#               archivage des journaux
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_barman.sh [-s <valeur>] [-w <n>] [-c <n>] [-n <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « barman check » signale déjà beaucoup, à condition qu'on ait réglé
# last_backup_maximum_age ; sans ce réglage, une sauvegarde vieille d'un an
# passe. La sonde ajoute donc ses propres seuils, et le nombre de sauvegardes
# réellement utilisables.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte barman
#
# Contrôles :
#   - vérification de Barman en échec → CRITICAL, avec son nom (connexion,
#     réplication, archivage, espace…)
#   - dernière sauvegarde réussie plus vieille que -w / -c heures (défaut 26 /
#     50), ou aucune → CRITICAL
#   - moins de -n sauvegardes utilisables (défaut 1) → CRITICAL
#   - dernière tentative en échec, ou sauvegarde en attente de ses journaux →
#     WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une complète par semaine :
#   ./check_barman.sh -w 170 -c 200 -n 4
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_barman]=/usr/bin/sudo /usr/lib/nagios/plugins/check_barman.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

serveurs=""
seuil_warning=26
seuil_critical=50
minimum=1
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Serveurs à surveiller, séparés par des virgules (défaut : tous les
      serveurs actifs)
  -w  Âge de la dernière sauvegarde de base avant WARNING, en heures (défaut
      26)
  -c  Âge de la dernière sauvegarde de base avant CRITICAL, en heures (défaut
      50)
  -n  Sauvegardes exigées par serveur (défaut 1)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "s:w:c:n:t:h" opt; do
    case $opt in
        s) serveurs="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical minimum delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in barman jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Barman"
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
appeler=(barman); [[ "$(id -u)" == "0" ]] && id barman >/dev/null 2>&1 && appeler=(runuser -u barman -- barman)
if [[ -n "$serveurs" ]]; then liste=$(tr ',' '\n' <<< "$serveurs")
else executer brut "${appeler[@]}" -f json list-servers; liste=$(jq -r 'to_entries[] | select((.value | tostring | test("inactive|disabled")) | not) | .key' <<< "$brut" 2>/dev/null); fi
[[ -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : aucun serveur configuré"; exit $UNKNOWN; }
total=0; doyen=0; utilisables=0
while IFS= read -r nom; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    # « check » sort en 1 dès qu'un contrôle échoue : le détail est dans la réponse
    codes_admis="0|1"; executer controle "${appeler[@]}" -f json check "$nom"
    jq -e --arg n "$nom" '.[$n] | type == "object"' <<< "$controle" >/dev/null 2>&1 || { signaler $CRITICAL "${nom} : serveur inconnu de Barman ou réponse illisible"; continue; }
    echecs=$(jq -r --arg n "$nom" '.[$n] | to_entries[] | select((.value | type) == "object" and (.value.status // .value.result) == "FAILED") | .key + (if (.value.hint // "") != "" then " (" + .value.hint + ")" else "" end)' <<< "$controle" | head -n 4 | paste -sd, | sed 's/,/, /g' | cut -c1-200)
    [[ -n "$echecs" ]] && signaler $CRITICAL "${nom} : ${echecs}"
    executer sauvegardes "${appeler[@]}" -f json list-backups "$nom"
    IFS="$SEP" read -r n derniere rate < <(jq -r --arg n "$nom" '[.[$n][]? | select(type == "object")] as $l | [$l[] | select((.status // "DONE") == "DONE")] as $b
        | [($b | length), ([$b[] | (.end_time_timestamp // 0) | tonumber] | max // 0), ($l | sort_by(.backup_id) | last | .status // "")] | map(tostring) | join("\u001f")' <<< "$sauvegardes")
    wait $! || lecture_ratee
    utilisables=$((utilisables + ${n:-0}))
    [[ "$rate" == "FAILED" ]] && signaler $WARNING "${nom} : dernière tentative en échec"
    # Sans tous ses journaux, la sauvegarde ne se restaure pas ; l'attente normale est de quelques minutes
    [[ "$rate" == "WAITING_FOR_WALS" ]] && signaler $WARNING "${nom} : dernière sauvegarde encore en attente de ses journaux"
    if (( ${n:-0} == 0 )); then signaler $CRITICAL "${nom} : aucune sauvegarde utilisable"; continue; fi
    LC_ALL=C awk -v a="$n" -v b="$minimum" 'BEGIN { exit !(a < b) }' && signaler $CRITICAL "${nom} : ${n} sauvegarde(s) pour ${minimum} exigée(s)"
    age_h=$(( ($(date +%s) - derniere) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernière sauvegarde il y a $(duree $((age_h * 3600)))"
done <<< "$liste"
mesure serveurs "$total"
mesure sauvegardes "$utilisables"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
conclure "${total} serveur(s), ${utilisables} sauvegarde(s) utilisables, la plus ancienne « dernière » date de ${doyen} h"
