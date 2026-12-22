#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zram.sh
# Description : Surveille l'échange compressé en mémoire (zram, zswap) : taux
#               de compression réel, occupation et pages incompressibles
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_zram.sh [-w <n>] [-c <n>] [-r <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Fedora, Debian et bien des cartes ARM échangent maintenant vers de la mémoire
# compressée. Tant que les pages se compriment à trois pour un, on y gagne ;
# avec des données déjà chiffrées ou compressées, on consomme de la mémoire
# pour rien.
#
# Contrôles :
#   - périphérique occupé à ≥ -w / -c % (défaut 80 / 95)
#   - taux de compression sous -r (défaut 1,5), au-delà de 64 Mo stockés →
#     WARNING
#   - ni zram ni zswap → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Carte ARM très sollicitée :
#   ./check_zram.sh -w 90 -c 98 -r 2
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_zram]=/usr/lib/nagios/plugins/check_zram.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=80
seuil_critical=95
taux_minimum=1.5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Occupation avant WARNING, en % (défaut 80)
  -c  Occupation avant CRITICAL, en % (défaut 95)
  -r  Taux de compression minimum (défaut 1.5)
AIDE
}

while getopts "w:c:r:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        r) taux_minimum="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical taux_minimum; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Zram"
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

total=0; taille=0; donnees=0; occupee=0; enorme=0; texte=""
for chemin in /sys/block/zram*; do
    [[ -r "${chemin}/mm_stat" ]] || continue
    capacite=$(cat "${chemin}/disksize"); (( capacite > 0 )) || continue
    total=$((total + 1)); nom=${chemin##*/}
    read -r origine compresse memoire _ _ _ _ geantes _ < "${chemin}/mm_stat"
    taille=$((taille + capacite)); donnees=$((donnees + origine)); occupee=$((occupee + memoire)); enorme=$((enorme + ${geantes:-0}))
    part=$((origine * 100 / capacite))
    comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} occupé à ${part} % ($(octets "$origine") sur $(octets "$capacite"))"
done
taux=$(LC_ALL=C awk -v d="$donnees" -v o="$occupee" 'BEGIN { printf "%.2f", (o > 0 ? d / o : 0) }')
if (( total == 0 )); then
    [[ "$(cat /sys/module/zswap/parameters/enabled 2>/dev/null)" == "Y" ]] || { echo "UNKNOWN - ${prefixe} : ni zram ni zswap sur cette machine"; exit $UNKNOWN; }
    read -r occupee donnees < <(awk '$1 == "Zswap:" { a = $2 * 1024 } $1 == "Zswapped:" { b = $2 * 1024 } END { print a + 0, b + 0 }' /proc/meminfo)
    taux=$(LC_ALL=C awk -v d="$donnees" -v o="$occupee" 'BEGIN { printf "%.2f", (o > 0 ? d / o : 0) }')
    texte="zswap : "
fi
(( donnees > 67108864 )) && LC_ALL=C awk -v t="$taux" -v m="$taux_minimum" 'BEGIN { exit !(t < m) }' && signaler $WARNING "compression de ${taux} pour 1 seulement (minimum ${taux_minimum})"
(( taille > 0 )) && mesure occupation "$((donnees * 100 / taille))" "%" "$seuil_warning" "$seuil_critical"
mesure donnees "$((donnees / 1048576))" "Mo"
mesure memoire_prise "$((occupee / 1048576))" "Mo"
mesure taux_compression "$taux"
mesure pages_incompressibles "$enorme"
conclure "${texte}$(octets "$donnees") stockés dans $(octets "$occupee") de mémoire (${taux} pour 1)${taille:+, capacité $(octets "$taille")}"
