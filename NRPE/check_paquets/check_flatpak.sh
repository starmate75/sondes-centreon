#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_flatpak.sh
# Description : Surveille les applications Flatpak : mises à jour en attente et
#               environnements d'exécution en fin de vie, que le gestionnaire
#               de paquets ignore
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_flatpak.sh [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Navigateur, messagerie, bureautique : sur un poste Linux récent, les
# logiciels les plus exposés sont souvent des Flatpak, qu'apt et dnf ne voient
# pas. Un environnement d'exécution en fin de vie ne reçoit plus de corrections
# et entraîne avec lui les applications qui l'utilisent.
#
# Contrôles :
#   - mises à jour en attente ≥ -w / -c (défaut 1 / 50)
#   - environnement en fin de vie encore installé → WARNING
#   - aucun dépôt configuré → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Poste mis à jour chaque semaine :
#   ./check_flatpak.sh -w 20
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_flatpak]=/usr/lib/nagios/plugins/check_flatpak.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=1
seuil_critical=50
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Mises à jour avant WARNING (défaut 1)
  -c  Mises à jour avant CRITICAL (défaut 50)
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
for outil in flatpak timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Flatpak"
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

executer depots flatpak remotes --columns=name
[[ -n "$depots" ]] || { echo "UNKNOWN - ${prefixe} : aucun dépôt Flatpak configuré"; exit $UNKNOWN; }
executer installes flatpak list --columns=application,branch,runtime
total=$(grep -c . <<< "$installes")
executer attente flatpak remote-ls --updates --columns=application
nombre=$(grep -c . <<< "$attente")
comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nombre} mise(s) à jour en attente : $(sort -u <<< "$attente" | head -5 | paste -sd, | sed 's/,/, /g')"
finis=""
while read -r reference; do
    [[ -z "$reference" ]] && continue
    motif=$(timeout "$delai" flatpak info "$reference" 2>/dev/null | sed -nE 's/^ *(End-of-life|Fin de vie)[^:]*: *//p' | head -1)
    [[ -n "$motif" ]] && finis+="${finis:+, }$(cut -d/ -f1,3 <<< "$reference")"
done < <(timeout "$delai" flatpak list --columns=ref,options 2>/dev/null | awk '/eol/ { print $1 }')
[[ -n "$finis" ]] && signaler $WARNING "en fin de vie : ${finis}"
mesure installes "$total"
mesure mises_a_jour "$nombre" "" "$seuil_warning" "$seuil_critical"
conclure "${total} élément(s) installé(s), à jour"
