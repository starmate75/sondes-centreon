#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_services_limites.sh
# Description : Compare la mémoire et le nombre de tâches de chaque service
#               systemd à ses propres limites (MemoryMax, TasksMax), et signale
#               ceux que le noyau a dû tuer
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_services_limites.sh [-w <n>] [-c <n>] [-E <valeur>]
#               [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un service bridé par MemoryMax ou TasksMax tombe alors que la machine a des
# ressources à revendre : « Resource temporarily unavailable » dans ses
# journaux, et rien dans les sondes de mémoire. TasksMax vaut 15 % du maximum
# du système quand personne ne l'a réglé.
#
# Lecture directe des cgroups v2 ; la mémoire récupérable du cache est déduite.
#
# Contrôles :
#   - mémoire ou tâches ≥ -w / -c % de la limite du service (défaut 80 / 95)
#   - processus tué par manque de mémoire dans le service sur -f minutes →
#     CRITICAL
#   - service sans limite : compté, non jugé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer les sessions de conteneurs :
#   ./check_services_limites.sh -E '^(docker|containerd)\.service$'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_services_limites]=/usr/lib/nagios/plugins/check_services_limites.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=80
seuil_critical=95
exclusion=""
fenetre=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Part de la limite avant WARNING, en % (défaut 80)
  -c  Part de la limite avant CRITICAL, en % (défaut 95)
  -E  Expression régulière des services à ignorer
  -f  Période de comptage des processus tués, en minutes (défaut 60)
AIDE
}

while getopts "w:c:E:f:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }

prefixe="Limites des services"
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

racine=/sys/fs/cgroup
[[ -f "${racine}/cgroup.controllers" ]] || { echo "UNKNOWN - ${prefixe} : cgroups v2 absents de cette machine"; exit $UNKNOWN; }
total=0; limites=0; maximum_memoire=0; maximum_taches=0; tues=0
while IFS= read -r dossier; do
    nom=${dossier##*/}
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); bride=0
    memoire_max=$(cat "${dossier}/memory.max" 2>/dev/null)
    if [[ "$memoire_max" =~ ^[0-9]+$ ]] && (( memoire_max > 0 )); then
        bride=1
        memoire=$(cat "${dossier}/memory.current" 2>/dev/null)
        cache=$(awk '$1 == "inactive_file" { print $2 }' "${dossier}/memory.stat" 2>/dev/null)
        part=$(( (${memoire:-0} - ${cache:-0}) * 100 / memoire_max ))
        (( part > maximum_memoire )) && maximum_memoire=$part
        comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} : mémoire à ${part} % de ses $(octets "$memoire_max")"
    fi
    taches_max=$(cat "${dossier}/pids.max" 2>/dev/null)
    if [[ "$taches_max" =~ ^[0-9]+$ ]] && (( taches_max > 0 )); then
        bride=1
        taches=$(cat "${dossier}/pids.current" 2>/dev/null)
        part=$(( ${taches:-0} * 100 / taches_max ))
        (( part > maximum_taches )) && maximum_taches=$part
        comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} : ${taches} tâche(s) sur ${taches_max} permises"
    fi
    limites=$((limites + bride))
done < <(find "$racine" -maxdepth 6 -type d -name '*.service' 2>/dev/null | sort)
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun service trouvé dans ${racine}"; exit $UNKNOWN; }
# Le compteur du noyau disparaît avec le service tué ; le message de systemd, lui, reste au journal
[[ -n "$(journalctl _PID=1 -n 1 -o cat --no-pager 2>/dev/null)" ]] || signaler $UNKNOWN "journal illisible par $(id -un), processus tués non comptés (groupe systemd-journal)"
while read -r nombre nom; do
    [[ -z "$nom" || ( -n "$exclusion" && "$nom" =~ $exclusion ) ]] && continue
    tues=$((tues + nombre)); signaler $CRITICAL "${nom} : ${nombre} processus tué(s) par manque de mémoire en ${fenetre} min"
done < <(journalctl MESSAGE_ID=fe6faa94e7774663a0da52717891d8ef --since "-${fenetre%.*} min" -o cat --no-pager -q 2>/dev/null | sed -nE 's/^([^ ]+\.service): .*OOM killer.*/\1/p' | sort | uniq -c)
mesure services "$total"
mesure services_limites "$limites"
mesure memoire_maximale "$maximum_memoire" "%" "$seuil_warning" "$seuil_critical"
mesure taches_maximales "$maximum_taches" "%" "$seuil_warning" "$seuil_critical"
mesure processus_tues "$tues" "" "" 1
conclure "${total} service(s) dont ${limites} avec limite, mémoire au plus à ${maximum_memoire} %, tâches au plus à ${maximum_taches} %"
