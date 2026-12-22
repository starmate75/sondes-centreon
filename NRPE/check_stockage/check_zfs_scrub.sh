#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zfs_scrub.sh
# Description : Vérifie que chaque pool ZFS est relu en entier régulièrement
#               (scrub) et ce que la dernière relecture a trouvé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zfs_scrub.sh [-p <valeur>] [-w <n>] [-c <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# check_zfs.sh dit si le pool va bien aujourd'hui ; celle-ci dit si quelqu'un
# l'a vérifié. Une resynchronisation après un changement de disque ne relit que
# ce qu'elle copie : elle ne remplace pas un scrub.
#
# Contrôles :
#   - aucune relecture, ou plus vieille que -w / -c jours (défaut 40 / 90)
#   - erreurs restantes après la relecture → CRITICAL ; données réparées →
#     WARNING
#   - relecture annulée ou en pause → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Relecture trimestrielle :
#   ./check_zfs_scrub.sh -w 100 -c 190
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_zfs_scrub]=/usr/lib/nagios/plugins/check_zfs_scrub.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

pools=""
seuil_warning=40
seuil_critical=90
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Pools à surveiller, séparés par des virgules (défaut : tous)
  -w  Âge de la relecture avant WARNING, en jours (défaut 40)
  -c  Âge de la relecture avant CRITICAL, en jours (défaut 90)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:w:c:t:h" opt; do
    case $opt in
        p) pools="$OPTARG" ;;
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
for outil in zpool timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Scrub ZFS"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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

if [[ -n "$pools" ]]; then liste=$(tr ',' '\n' <<< "$pools"); else executer liste zpool list -H -o name; fi
[[ -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : aucun pool ZFS"; exit $UNKNOWN; }
total=0; doyen=0; encours=""
while read -r pool; do
    [[ -z "$pool" ]] && continue
    total=$((total + 1))
    executer rapport env LC_ALL=C zpool status "$pool"
    # La ligne « scan: » et ses suites, ramenées sur une ligne
    ligne=$(awk '/^ *scan:/ { s = 1 } /^ *(config|errors|see|action|status|remove|checkpoint):/ && !/scan:/ { s = 0 } s { printf "%s ", $0 }' <<< "$rapport" | tr -s ' \t' ' ')
    case $ligne in
        *"scrub in progress"*) encours+="${encours:+, }${pool} ($(grep -oE '[0-9.]+% done' <<< "$ligne" | cut -d% -f1) %)"; continue ;;
        *"scrub paused"*) signaler $WARNING "${pool} : relecture en pause"; continue ;;
        *"scrub repaired"*) repare=$(sed -nE 's/.*scrub repaired ([^ ]+) in .*/\1/p' <<< "$ligne"); restantes=$(sed -nE 's/.* with ([0-9]+) errors on .*/\1/p' <<< "$ligne"); quand=$(sed -nE 's/.* errors on (.*)$/\1/p' <<< "$ligne")
            [[ "$repare" =~ ^0B?$ ]] || signaler $WARNING "${pool} : ${repare} réparés, un disque faiblit"
            (( ${restantes:-0} > 0 )) && signaler $CRITICAL "${pool} : ${restantes} erreur(s) non réparée(s) (zpool status -v)" ;;
        *"scrub canceled on"*) quand=${ligne##*canceled on }; signaler $WARNING "${pool} : dernière relecture annulée" ;;
        *resilver*) signaler $WARNING "${pool} : une resynchronisation a effacé la date du dernier scrub, en relancer un"; continue ;;
        *) signaler $CRITICAL "${pool} : jamais relu (zpool scrub ${pool})"; continue ;;
    esac
    instant=$(LC_ALL=C date -d "$quand" +%s 2>/dev/null) || { signaler $UNKNOWN "${pool} : date de relecture illisible"; continue; }
    age=$(( ($(date +%s) - instant) / 86400 )); (( age > doyen )) && doyen=$age
    comparer "$age" "$seuil_warning" "$seuil_critical" "${pool} : relu il y a ${age} j"
done <<< "$liste"
mesure pools "$total"
mesure age_maximal "$doyen" "j" "$seuil_warning" "$seuil_critical"
conclure "${total} pool(s), dernière relecture il y a ${doyen} j au plus, aucune erreur${encours:+, en cours : ${encours}}"
