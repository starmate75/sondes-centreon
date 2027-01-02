#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_livepatch.sh
# Description : Vérifie que les correctifs à chaud du noyau (kpatch, Ubuntu
#               Livepatch, KernelCare) sont chargés et appliqués
# Version     : 1.1
# Modif       : 1.1 : tableau des états renommé, il masquait une variable
# Usage       : ./check_livepatch.sh [-A] [-b <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un correctif à chaud dispense de redémarrer, à condition d'être réellement
# actif. Chargé mais désactivé, ou bloqué en transition par un processus
# endormi dans la fonction à remplacer, il ne protège de rien. Au redémarrage,
# il doit aussi se recharger.
#
# Contrôles :
#   - correctif chargé mais désactivé → CRITICAL
#   - transition toujours en cours après -b minutes (défaut 60) → WARNING, avec
#     le processus qui bloque
#   - aucun correctif chargé → WARNING, sauf avec -A
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Aucun correctif n'est attendu entre deux noyaux :
#   ./check_livepatch.sh -A
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_livepatch]=/usr/lib/nagios/plugins/check_livepatch.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

absence_ok=0
blocage=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -A  Aucun correctif chargé n'est pas une anomalie
  -b  Transition bloquée depuis N minutes avant WARNING (défaut 60)
AIDE
}

while getopts "Ab:h" opt; do
    case $opt in
        A) absence_ok=1 ;;
        b) blocage="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$blocage" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour blocage : ${blocage}"; exit $UNKNOWN; }

prefixe="Correctifs à chaud"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a etats=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${etats[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

[[ -d /sys/kernel/livepatch ]] || { echo "UNKNOWN - ${prefixe} : ce noyau est compilé sans livepatch"; exit $UNKNOWN; }
total=0; noms=""
for chemin in /sys/kernel/livepatch/*/; do
    [[ -e "${chemin}enabled" ]] || continue
    nom=$(basename "$chemin"); total=$((total + 1)); noms+="${noms:+, }${nom}"
    if [[ "$(cat "${chemin}enabled" 2>/dev/null)" != "1" ]]; then signaler $CRITICAL "${nom} chargé mais désactivé"; continue; fi
    [[ "$(cat "${chemin}transition" 2>/dev/null)" == "1" ]] || continue
    age=$(( ($(date +%s) - $(stat -c %Y "$chemin")) / 60 ))
    LC_ALL=C awk -v a="$age" -v b="$blocage" 'BEGIN { exit !(a >= b) }' || continue
    retardataire=$(grep -lsE '^[01]$' /proc/[0-9]*/patch_state 2>/dev/null | xargs -r grep -ls '^0$' 2>/dev/null | head -1 | cut -d/ -f3)
    signaler $WARNING "${nom} en transition depuis ${age} min${retardataire:+, bloqué par $(cat "/proc/${retardataire}/comm" 2>/dev/null) (${retardataire})}"
done
(( total == 0 && absence_ok == 0 )) && signaler $WARNING "aucun correctif à chaud chargé pour le noyau $(uname -r)"
mesure correctifs "$total"
conclure "${total} correctif(s) actif(s) sur $(uname -r)${noms:+ : ${noms}}"
