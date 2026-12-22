#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_snapper.sh
# Description : Surveille les instantanés Snapper de chaque configuration :
#               dernier en date, nombre et nettoyage automatique
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_snapper.sh [-C <valeur>] [-w <n>] [-c <n>] [-n <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Deux pannes opposées : la minuterie arrêtée, et plus aucun instantané ; ou le
# nettoyage arrêté, et des centaines d'instantanés qui retiennent l'espace de
# fichiers effacés depuis longtemps. Un instantané n'est pas une sauvegarde :
# il disparaît avec le disque.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - dernier instantané plus vieux que -w / -c heures (défaut 26 / 50), si la
#     chronologie est activée
#   - instantanés ≥ -n (défaut 100) → WARNING
#   - minuterie de chronologie ou de nettoyage arrêtée → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Seule la racine, prise à chaque mise à jour :
#   ./check_snapper.sh -C root -w 400 -c 900
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_snapper]=/usr/bin/sudo /usr/lib/nagios/plugins/check_snapper.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

configurations=""
seuil_warning=26
seuil_critical=50
plafond=100
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -C  Configurations, séparées par des virgules (défaut : toutes)
  -w  Âge du dernier instantané avant WARNING, en heures (défaut 26)
  -c  Âge du dernier instantané avant CRITICAL, en heures (défaut 50)
  -n  Instantanés par configuration avant WARNING (défaut 100)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "C:w:c:n:t:h" opt; do
    case $opt in
        C) configurations="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) plafond="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical plafond delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snapper jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Snapper"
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
export LC_ALL=C.UTF-8
if [[ -n "$configurations" ]]; then liste=$(tr ',' '\n' <<< "$configurations")
else executer brut snapper --jsonout list-configs; liste=$(jq -r '.configs[].config' <<< "$brut" 2>/dev/null); fi
[[ -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : aucune configuration"; exit $UNKNOWN; }
total=0; doyen=0; nombre_max=0; chronologie=0; force=0; [[ -n "$configurations" ]] && force=1
while IFS= read -r nom; do
    [[ -z "$nom" ]] && continue
    executer releve snapper -c "$nom" --jsonout list --columns number,date
    jq -e --arg n "$nom" '.[$n] | type == "array"' <<< "$releve" >/dev/null 2>&1 || { signaler $UNKNOWN "${nom} : réponse illisible"; continue; }
    total=$((total + 1)); n=$(jq --arg n "$nom" '[.[$n][] | select(.number != 0)] | length' <<< "$releve"); (( n > nombre_max )) && nombre_max=$n
    comparer "$n" "$plafond" "" "${nom} : ${n} instantanés, nettoyage à vérifier"
    suivi=$(timeout "$delai" snapper -c "$nom" --jsonout get-config 2>/dev/null | jq -r '.TIMELINE_CREATE // empty' 2>/dev/null)
    [[ "$suivi" == "yes" ]] && chronologie=1
    [[ "$suivi" == "yes" || "$force" == "1" ]] || continue
    derniere=$(jq -r --arg n "$nom" '[.[$n][] | select(.number != 0) | .date] | max // empty' <<< "$releve")
    [[ -n "$derniere" ]] || { signaler $CRITICAL "${nom} : aucun instantané"; continue; }
    age_h=$(( ($(date +%s) - $(date -d "$derniere" +%s)) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernier instantané il y a $(duree $((age_h * 3600)))"
done <<< "$liste"
(( chronologie == 1 )) && ! systemctl is-active --quiet snapper-timeline.timer && signaler $WARNING "minuterie snapper-timeline arrêtée"
systemctl is-active --quiet snapper-cleanup.timer || signaler $WARNING "minuterie snapper-cleanup arrêtée : rien n'est effacé"
mesure configurations "$total"
mesure instantanes_maximum "$nombre_max" "" "$plafond"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
conclure "${total} configuration(s), ${nombre_max} instantané(s) au plus, le dernier il y a ${doyen} h"
