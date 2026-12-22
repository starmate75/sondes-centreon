#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_coredumps.sh
# Description : Compte les programmes qui ont planté (segfault, abort) et
#               laissé un core dump chez systemd-coredump, et donne le plus
#               fréquent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_coredumps.sh [-f <n>] [-w <n>] [-c <n>] [-E <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un service relancé par systemd après chaque segfault paraît toujours actif :
# seul le core dump raconte ce qui s'est passé. C'est souvent le premier signe
# d'une bibliothèque incompatible après une mise à jour, ou d'une mémoire
# défectueuse.
#
# Droits : root, donc sudo dans la commande NRPE ; sinon seuls les plantages du
# compte sont visibles
#
# Contrôles :
#   - plantages sur la période ≥ -w / -c (défaut 1 / 10), avec le programme et
#     le signal
#   - les core dumps déjà purgés du disque sont comptés : leur trace reste au
#     journal
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer un programme connu pour planter :
#   ./check_coredumps.sh -E '^(chrome|firefox)$' -f 168
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_coredumps]=/usr/bin/sudo /usr/lib/nagios/plugins/check_coredumps.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

fenetre=24
seuil_warning=1
seuil_critical=10
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Période examinée, en heures (défaut 24)
  -w  Plantages avant WARNING (défaut 1)
  -c  Plantages avant CRITICAL (défaut 10)
  -E  Expression régulière des programmes à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:w:c:E:t:h" opt; do
    case $opt in
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in coredumpctl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Plantages"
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
[[ "$(sysctl -n kernel.core_pattern 2>/dev/null)" == *systemd-coredump* ]] || { echo "UNKNOWN - ${prefixe} : le noyau n'envoie pas ses core dumps à systemd-coredump (kernel.core_pattern)"; exit $UNKNOWN; }
# Code 1 : aucun core dump sur la période
codes_admis="0|1"
executer liste coredumpctl --since "@$(( $(date +%s) - ${fenetre%.*} * 3600 ))" --json=short --no-pager -q list
(( code_retour == 1 )) && [[ -s "$journal_erreurs" ]] && ! grep -qi 'no coredumps' "$journal_erreurs" && { echo "UNKNOWN - ${prefixe} : $(tail -1 "$journal_erreurs" | cut -c1-140)"; exit $UNKNOWN; }
[[ -z "$liste" ]] && liste="[]"
total=0; detail=""
while IFS="$SEP" read -r programme nombre signal; do
    [[ -z "$programme" ]] && continue
    [[ -n "$exclusion" && "$programme" =~ $exclusion ]] && continue
    total=$((total + nombre))
    detail+="${detail:+, }${programme} ×${nombre} ($(kill -l "$signal" 2>/dev/null || echo "signal ${signal}"))"
done < <(jq -r 'group_by(.exe)[] | [(.[0].exe // "inconnu" | split("/") | last), length, (last.sig // 0)] | map(tostring) | join("\u001f")' <<< "$liste" | sort -t "$SEP" -k2,2nr)
wait $! || lecture_ratee
comparer "$total" "$seuil_warning" "$seuil_critical" "${total} plantage(s) en ${fenetre} h : ${detail}"
mesure plantages "$total" "" "$seuil_warning" "$seuil_critical"
conclure "aucun programme n'a planté en ${fenetre} h"
