#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_btrfs_scrub.sh
# Description : Vérifie que chaque volume Btrfs est relu en entier
#               régulièrement (scrub), et que la dernière relecture n'a trouvé
#               aucune erreur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_btrfs_scrub.sh [-p <valeur>] [-w <n>] [-c <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les sommes de contrôle de Btrfs ne protègent que ce qu'on lit. Un secteur
# abîmé dans une archive jamais ouverte attend le jour où l'autre disque sera
# mort aussi. Aucune distribution ne programme cette relecture d'elle-même,
# sauf openSUSE.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - aucune relecture, ou plus vieille que -w / -c jours (défaut 40 / 90)
#   - erreurs non corrigées → CRITICAL ; corrigées → WARNING : le disque
#     faiblit
#   - relecture interrompue → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Relecture trimestrielle :
#   ./check_btrfs_scrub.sh -w 100 -c 190
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_btrfs_scrub]=/usr/bin/sudo /usr/lib/nagios/plugins/check_btrfs_scrub.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

points=""
seuil_warning=40
seuil_critical=90
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Points de montage, séparés par des virgules (défaut : tous les volumes
      Btrfs montés)
  -w  Âge de la relecture avant WARNING, en jours (défaut 40)
  -c  Âge de la relecture avant CRITICAL, en jours (défaut 90)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:w:c:t:h" opt; do
    case $opt in
        p) points="$OPTARG" ;;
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
for outil in btrfs timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Scrub Btrfs"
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
if [[ -n "$points" ]]; then mapfile -t volumes < <(tr ',' '\n' <<< "$points")
else mapfile -t volumes < <(findmnt -rn -t btrfs -o UUID,TARGET 2>/dev/null | awk '!vu[$1]++ { print $2 }'); fi
(( ${#volumes[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun volume Btrfs monté"; exit $UNKNOWN; }
doyen=0; corrigees=0; perdues=0
for v in "${volumes[@]}"; do
    executer rapport env LC_ALL=C btrfs scrub status -R "$v"
    depart=$(sed -nE 's/^Scrub (started|resumed): +//p' <<< "$rapport" | tail -1)
    [[ -z "$depart" ]] && { signaler $CRITICAL "${v} : jamais relu (btrfs scrub start ${v})"; continue; }
    situation=$(sed -nE 's/^Status: +//p' <<< "$rapport")
    age=$(( ($(date +%s) - $(LC_ALL=C date -d "$depart" +%s)) / 86400 )); (( age > doyen )) && doyen=$age
    c1=$(sed -nE 's/^[[:space:]]*corrected_errors: +//p' <<< "$rapport"); c2=$(sed -nE 's/^[[:space:]]*uncorrectable_errors: +//p' <<< "$rapport")
    corrigees=$((corrigees + ${c1:-0})); perdues=$((perdues + ${c2:-0}))
    (( ${c2:-0} > 0 )) && signaler $CRITICAL "${v} : ${c2} erreur(s) non corrigée(s), données perdues (fichiers nommés dans dmesg)"
    (( ${c1:-0} > 0 )) && signaler $WARNING "${v} : ${c1} erreur(s) corrigée(s) grâce à la redondance"
    [[ "$situation" =~ ^(aborted|interrupted) ]] && signaler $WARNING "${v} : dernière relecture interrompue"
    comparer "$age" "$seuil_warning" "$seuil_critical" "${v} : dernière relecture il y a ${age} j"
done
mesure volumes "${#volumes[@]}"
mesure age_maximal "$doyen" "j" "$seuil_warning" "$seuil_critical"
mesure erreurs_corrigees "$corrigees" "" 1
mesure erreurs_perdues "$perdues" "" "" 1
conclure "${#volumes[@]} volume(s) relus, le plus ancien il y a ${doyen} j, aucune erreur"
