#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gpu_amd.sh
# Description : Surveille les cartes graphiques AMD (pilote amdgpu) :
#               température, mémoire, puissance, ventilateur et erreurs de
#               mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_gpu_amd.sh [-w <n>] [-c <n>] [-m <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Tout est lu dans /sys, sans ROCm ni rocm-smi. La température jugée est celle
# du point le plus chaud (« junction »), dont dépend le bridage, et non celle
# affichée par la plupart des outils.
#
# Contrôles :
#   - température ≥ -w / -c °C (défaut 90 / 105)
#   - mémoire vidéo ≥ -m % (défaut 95) → WARNING
#   - erreurs de mémoire non corrigées → CRITICAL (cartes professionnelles)
#   - aucune carte AMD → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur de calcul à mémoire pleine :
#   ./check_gpu_amd.sh -m 100 -c 100
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_gpu_amd]=/usr/lib/nagios/plugins/check_gpu_amd.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=90
seuil_critical=105
memoire=95

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Température la plus haute avant WARNING, en °C (défaut 90)
  -c  Température la plus haute avant CRITICAL, en °C (défaut 105)
  -m  Mémoire vidéo occupée avant WARNING, en % (défaut 95)
AIDE
}

while getopts "w:c:m:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) memoire="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical memoire; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="GPU AMD"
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

racine=/sys/class/drm
total=0; chaud_max=0; occupation_max=0; watts_total=0; usage_max=0
for carte in "${racine}"/card[0-9] "${racine}"/card[0-9][0-9]; do
    d="${carte}/device"
    [[ "$(cat "${d}/vendor" 2>/dev/null)" == "0x1002" && -r "${d}/gpu_busy_percent" ]] || continue
    total=$((total + 1)); nom=${carte##*/}; chaud=0; watts=0
    for h in "${d}"/hwmon/hwmon*; do
        [[ -d "$h" ]] || continue
        for t in "${h}"/temp*_input; do [[ -r "$t" ]] && v=$(($(cat "$t") / 1000)) && (( v > chaud )) && [[ "$(cat "${t%_input}_label" 2>/dev/null)" != "mem" ]] && chaud=$v; done
        p=$(cat "${h}/power1_average" "${h}/power1_input" 2>/dev/null | head -n 1); watts=$(( ${p:-0} / 1000000 ))
        v=$(cat "${h}/fan1_input" 2>/dev/null); mini=$(cat "${h}/fan1_target" 2>/dev/null)
        [[ "$v" == "0" ]] && (( ${mini:-0} > 0 )) && signaler $CRITICAL "${nom} : ventilateur arrêté alors qu'il devrait tourner à ${mini} tr/min"
    done
    utilise=$(cat "${d}/mem_info_vram_used" 2>/dev/null); taille=$(cat "${d}/mem_info_vram_total" 2>/dev/null)
    occupation=$(( ${taille:-0} > 0 ? ${utilise:-0} * 100 / taille : 0 )); usage=$(cat "${d}/gpu_busy_percent")
    (( chaud > chaud_max )) && chaud_max=$chaud; (( occupation > occupation_max )) && occupation_max=$occupation; (( usage > usage_max )) && usage_max=$usage
    watts_total=$((watts_total + watts))
    comparer "$chaud" "$seuil_warning" "$seuil_critical" "${nom} à ${chaud} °C"
    comparer "$occupation" "$memoire" "" "${nom} : mémoire vidéo à ${occupation} %"
    for r in "${d}"/ras/*_err_count; do
        [[ -r "$r" ]] || continue
        n=$(awk '/^ue/ { print $2 + 0 }' "$r"); bloc=$(basename "$r" _err_count)
        (( ${n:-0} > 0 )) && signaler $CRITICAL "${nom} : ${n} erreur(s) non corrigée(s) (${bloc})"
    done
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune carte AMD gérée par amdgpu"; exit $UNKNOWN; }
mesure cartes "$total"
mesure temperature_maximale "$chaud_max" "" "$seuil_warning" "$seuil_critical"
mesure occupation_memoire "$occupation_max" "%" "$memoire"
mesure utilisation "$usage_max" "%"
mesure puissance "$watts_total" "W"
conclure "${total} carte(s), ${chaud_max} °C, ${usage_max} % d'activité, mémoire à ${occupation_max} %, ${watts_total} W"
