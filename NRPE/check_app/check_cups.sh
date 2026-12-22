#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cups.sh
# Description : Contrôle un serveur d'impression CUPS : imprimantes désactivées
#               ou qui refusent les travaux, et travaux bloqués en file
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cups.sh [-s <valeur>] [-i <valeur>] [-w <n>] [-c <n>]
#               [-a <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Après une erreur, CUPS désactive l'imprimante (politique stop-printer, la
# valeur par défaut) et continue d'accepter les travaux. Personne ne reçoit
# d'erreur et rien ne sort, jusqu'à ce qu'on la réactive avec cupsenable.
#
# Contrôles :
#   - planificateur arrêté ou injoignable → CRITICAL
#   - imprimante désactivée → CRITICAL, avec le motif ; imprimante qui refuse
#     les travaux → WARNING
#   - travaux en file ≥ -w / -c (défaut 20 / 100)
#   - plus vieux travail ≥ -a minutes (défaut 60) → WARNING
#   - imprimante demandée par -i absente → CRITICAL ; aucune imprimante →
#     UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_cups]=/usr/lib/nagios/plugins/check_cups.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

serveur=""
imprimantes=""
travaux_warning=20
travaux_critical=100
age=60
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Serveur CUPS distant (machine locale par défaut)
  -i  Imprimantes à contrôler, séparées par des virgules (toutes par défaut)
  -w  Travaux en file avant WARNING (défaut 20)
  -c  Travaux en file avant CRITICAL (défaut 100)
  -a  Âge du plus vieux travail avant WARNING, en minutes (défaut 60)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "s:i:w:c:a:t:h" opt; do
    case $opt in
        s) serveur="$OPTARG" ;;
        i) imprimantes="$OPTARG" ;;
        w) travaux_warning="$OPTARG" ;;
        c) travaux_critical="$OPTARG" ;;
        a) age="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in travaux_warning travaux_critical age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in lpstat timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="CUPS"
etat=$OK
problemes=()
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

interroger() { LC_ALL=C timeout "$delai" lpstat ${serveur:+-h "$serveur"} "$@" 2>&1; }
essai=$(interroger -r)
[[ "$essai" == *"is running"* ]] || { echo "CRITICAL - ${prefixe} : planificateur arrêté ou injoignable (${essai:0:120})"; exit $CRITICAL; }
etats=$(interroger -p)
declare -A connues
voulues=",${imprimantes},"
total=0
while IFS="$SEP" read -r nom statut motif; do
    [[ -z "$nom" ]] && continue
    connues[$nom]=1
    [[ -n "$imprimantes" && "$voulues" != *",${nom},"* ]] && continue
    total=$((total + 1))
    [[ "$statut" == "disabled" ]] && signaler $CRITICAL "imprimante ${nom} désactivée${motif:+ (${motif})}"
# Le motif suit sur la ligne suivante, en retrait
done < <(awk -v sep="$SEP" '
    /^printer / { if (n != "") print n sep e sep m; n = $2; m = ""; e = ($0 ~ / disabled since /) ? "disabled" : "enabled"; next }
    /^[ \t]/ && m == "" { m = $0; sub(/^[ \t]+/, "", m); m = substr(m, 1, 100) }
    END { if (n != "") print n sep e sep m }' <<< "$etats")
while read -r nom; do
    [[ -n "$imprimantes" && "$voulues" != *",${nom},"* ]] && continue
    [[ -n "$nom" ]] && signaler $WARNING "imprimante ${nom} refuse les travaux"
done < <(interroger -a | awk '/ not accepting requests / { print $1 }')
IFS=',' read -r -a liste <<< "$imprimantes"
for nom in "${liste[@]}"; do [[ -n "${connues[$nom]:-}" ]] || signaler $CRITICAL "imprimante ${nom} absente"; done
(( total == 0 && etat == OK )) && { echo "UNKNOWN - ${prefixe} : aucune imprimante déclarée"; exit $UNKNOWN; }
travaux=0; plus_vieux=0; maintenant=$(date +%s)
while read -r travail _ _ date_depot; do
    [[ -z "$date_depot" ]] && continue
    [[ -n "$imprimantes" && "$voulues" != *",${travail%-*},"* ]] && continue
    travaux=$((travaux + 1))
    depot=$(LC_ALL=C date -d "$date_depot" +%s 2>/dev/null) || continue
    (( maintenant - depot > plus_vieux )) && plus_vieux=$((maintenant - depot))
done < <(interroger -W not-completed -o)
comparer "$travaux" "$travaux_warning" "$travaux_critical" "${travaux} travaux en file"
(( plus_vieux >= ${age%.*} * 60 )) && signaler $WARNING "un travail attend depuis $(duree "$plus_vieux")"
mesure imprimantes "$total"
mesure travaux "$travaux" "" "$travaux_warning" "$travaux_critical"
mesure plus_vieux_travail "$plus_vieux" s "$((${age%.*} * 60))"
conclure "${total} imprimante(s) en service, ${travaux} travail(aux) en file"
