#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_timeshift.sh
# Description : Vérifie les instantanés Timeshift d'un poste : programmation
#               active, dernier instantané et disque de destination
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_timeshift.sh [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Timeshift protège le système, pas les documents : /home est exclu d'origine.
# Il s'arrête aussi en silence quand le disque externe n'est pas branché, et
# l'instantané d'avant la mauvaise mise à jour n'existe pas.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - aucune programmation active → WARNING
#   - dernier instantané plus vieux que -w / -c jours (défaut 2 / 8), ou aucun
#     → CRITICAL
#   - disque de destination absent → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Instantané hebdomadaire :
#   ./check_timeshift.sh -w 8 -c 15
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_timeshift]=/usr/bin/sudo /usr/lib/nagios/plugins/check_timeshift.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=2
seuil_critical=8
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Âge du dernier instantané avant WARNING, en jours (défaut 2)
  -c  Âge du dernier instantané avant CRITICAL, en jours (défaut 8)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:t:h" opt; do
    case $opt in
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
for outil in timeshift jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Timeshift"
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
reglages=/etc/timeshift/timeshift.json
[[ -r "$reglages" ]] || { signaler $CRITICAL "Timeshift n'a jamais été configuré"; conclure ""; }
uuid=$(jq -r '.backup_device_uuid // ""' "$reglages"); btrfs=$(jq -r '.btrfs_mode' "$reglages")
rythmes=$(jq -r 'to_entries[] | select((.key | startswith("schedule_")) and .value == "true") | .key' "$reglages" | sed 's/schedule_//;s/monthly/mensuel/;s/weekly/hebdomadaire/;s/daily/quotidien/;s/hourly/horaire/;s/boot/au démarrage/' | paste -sd, | sed 's/,/, /g')
[[ -n "$uuid" ]] || { signaler $CRITICAL "aucun disque de destination choisi"; conclure ""; }
[[ -e "/dev/disk/by-uuid/${uuid}" ]] || { signaler $CRITICAL "disque de destination absent (${uuid})"; conclure ""; }
[[ -n "$rythmes" ]] || signaler $WARNING "aucune programmation active"
# Sort en 1 quand il n'y a rien à lister
codes_admis="0|1"; executer liste timeshift --list --scripted
# Lignes du tableau : « 0  >  2026-12-22_19-45-38  O D  commentaire »
dates=$(grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}' <<< "$liste" | sort -u)
nombre=$(grep -c . <<< "$dates"); age=0
if (( nombre == 0 )); then signaler $CRITICAL "aucun instantané"
else
    derniere=$(tail -n 1 <<< "$dates"); age=$(( ($(date +%s) - $(date -d "${derniere%_*} $(tr '-' ':' <<< "${derniere#*_}")" +%s)) / 86400 ))
    comparer "$age" "$seuil_warning" "$seuil_critical" "dernier instantané il y a ${age} j"
fi
mesure instantanes "$nombre"
mesure age_dernier "$age" "j" "$seuil_warning" "$seuil_critical"
conclure "${nombre} instantané(s), le dernier il y a ${age} j (${rythmes}$([[ "$btrfs" == "true" ]] && echo ", Btrfs"))"
