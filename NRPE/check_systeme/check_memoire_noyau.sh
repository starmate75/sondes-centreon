#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_memoire_noyau.sh
# Description : Surveille la mémoire prise par le noyau lui-même (slab non
#               récupérable, piles, tables de pages), qu'aucun processus ne
#               montre
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_memoire_noyau.sh [-w <n>] [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Mémoire pleine, et la somme des processus n'en explique que la moitié : le
# reste est au noyau. Un pilote ou un module qui fuit fait grossir le slab non
# récupérable pendant des semaines, jusqu'à l'OOM killer qui tue alors un
# innocent.
#
# Le nom du cache fautif n'est lisible que par root (/proc/slabinfo). La
# mémoire de ZFS (ARC) n'est pas comptée ici.
#
# Contrôles :
#   - slab non récupérable + piles + tables de pages + percpu ≥ -w / -c % de la
#     mémoire (défaut 15 / 30)
#   - les trois plus gros caches du slab sont nommés si la sonde s'exécute par
#     sudo
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Machine de 512 Mo, où le noyau pèse plus :
#   ./check_memoire_noyau.sh -w 30 -c 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_memoire_noyau]=/usr/lib/nagios/plugins/check_memoire_noyau.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=15
seuil_critical=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Part de la mémoire avant WARNING, en % (défaut 15)
  -c  Part de la mémoire avant CRITICAL, en % (défaut 30)
AIDE
}

while getopts "w:c:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Mémoire du noyau"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

read -r totale slab piles pages percpu < <(awk '{ v[$1] = $2 } END { print v["MemTotal:"] + 0, v["SUnreclaim:"] + 0, v["KernelStack:"] + 0, v["PageTables:"] + v["SecPageTables:"] + 0, v["Percpu:"] + 0 }' /proc/meminfo)
(( totale > 0 )) || { echo "UNKNOWN - ${prefixe} : /proc/meminfo illisible"; exit $UNKNOWN; }
somme=$((slab + piles + pages + percpu))
part=$(LC_ALL=C awk -v s="$somme" -v t="$totale" 'BEGIN { printf "%.1f", s * 100 / t }')
caches=$(awk 'NR > 2 { print $3 * $4 / 1048576, $1 }' /proc/slabinfo 2>/dev/null | LC_ALL=C sort -rn | head -3 | LC_ALL=C awk '{ printf "%s%s %d Mo", (NR > 1 ? ", " : ""), $2, $1 }')
comparer "$part" "$seuil_warning" "$seuil_critical" "noyau : $(octets $((somme * 1024))), soit ${part} % de la mémoire${caches:+, principaux caches : ${caches}}"
mesure part "$part" "%" "$seuil_warning" "$seuil_critical"
mesure slab_non_recuperable "$((slab / 1024))" "Mo"
mesure piles "$((piles / 1024))" "Mo"
mesure tables_de_pages "$((pages / 1024))" "Mo"
conclure "noyau : $(octets $((somme * 1024))), soit ${part} % de la mémoire (slab $(octets $((slab * 1024))), tables de pages $(octets $((pages * 1024))))"
