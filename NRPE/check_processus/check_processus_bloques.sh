#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_processus_bloques.sh
# Description : Repère les processus figés en attente du disque ou du réseau
#               (état D), que même kill -9 n'arrête pas
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_processus_bloques.sh [-d <n>] [-w <n>] [-c <n>]
#               [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une charge à 200 et un processeur au repos : des dizaines de processus
# attendent un partage NFS disparu ou un disque à l'agonie. Ils ne meurent pas,
# s'accumulent à chaque passage de cron, et seul un redémarrage les libère.
#
# Un passage bref dans cet état est normal. Seuls comptent les processus restés
# figés d'un bout à l'autre de la mesure.
#
# Contrôles :
#   - processus restés en état D pendant toute la mesure ≥ -w / -c (défaut 1 /
#     5), avec la fonction du noyau qui les retient
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Observation plus longue :
#   ./check_processus_bloques.sh -d 15 -c 10
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_processus_bloques]=/usr/lib/nagios/plugins/check_processus_bloques.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

duree_mesure=5
seuil_warning=1
seuil_critical=5
exclusion="^(kworker|jbd2|txg_sync|md[0-9]+_|usb-storage|dm)"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Durée d'observation, en secondes (défaut 5)
  -w  Processus figés avant WARNING (défaut 1)
  -c  Processus figés avant CRITICAL (défaut 5)
  -E  Expression régulière des programmes à ignorer (défaut : fils du noyau qui
      attendent le disque par nature)
AIDE
}

while getopts "d:w:c:E:h" opt; do
    case $opt in
        d) duree_mesure="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in duree_mesure seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Processus figés"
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

# Numéro, date de départ et commutations : un processus qui a tourné entre-temps n'est pas figé
photo() {
    awk 'FNR == 1 { l = $0; pid = $1; sub(/^.*\) /, "", l); split(l, c, " "); if (c[1] == "D") print pid, c[20] }' /proc/[0-9]*/stat 2>/dev/null | while read -r pid depart; do
        echo "${pid} ${depart} $(awk '/ctxt_switches/ { s += $2 } END { print s + 0 }' "/proc/${pid}/status" 2>/dev/null)"
    done | sort
}
avant=$(photo); sleep "$duree_mesure"; apres=$(photo)
nombre=0; detail=""
while read -r pid _; do
    [[ -z "$pid" ]] && continue
    programme=$(cat "/proc/${pid}/comm" 2>/dev/null) || continue
    [[ -n "$exclusion" && "$programme" =~ $exclusion ]] && continue
    nombre=$((nombre + 1))
    (( nombre > 4 )) && continue
    attente=$(cat "/proc/${pid}/wchan" 2>/dev/null); [[ "$attente" == "0" ]] && attente=""
    detail+="${detail:+, }${programme} (${pid}${attente:+, ${attente}})"
done < <(comm -12 <(echo "$avant") <(echo "$apres"))
comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nombre} processus figé(s) : ${detail}"
passagers=$(grep -c . <<< "$apres")
mesure processus_figes "$nombre" "" "$seuil_warning" "$seuil_critical"
mesure attentes_passageres "$passagers"
conclure "aucun processus figé en ${duree_mesure} s, ${passagers} en attente passagère"
