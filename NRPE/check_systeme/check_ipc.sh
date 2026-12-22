#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ipc.sh
# Description : Surveille les sémaphores et la mémoire partagée System V :
#               limites du noyau presque atteintes et segments orphelins
#               laissés par un programme tué
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_ipc.sh [-w <n>] [-c <n>] [-o <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Oracle, PostgreSQL ou un vieux progiciel refusent de démarrer avec « No space
# left on device » : ce ne sont pas les disques, mais les jeux de sémaphores.
# Chaque arrêt brutal en laisse quelques-uns, jusqu'à la limite.
#
# Contrôles :
#   - jeux de sémaphores, sémaphores ou segments ≥ -w / -c % de la limite du
#     noyau (défaut 80 / 95)
#   - segments que plus aucun processus n'utilise : ≥ -o Mo (défaut 512) →
#     WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur Oracle :
#   ./check_ipc.sh -w 70 -o 4096
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_ipc]=/usr/lib/nagios/plugins/check_ipc.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=80
seuil_critical=95
orphelins=512

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Occupation avant WARNING, en % (défaut 80)
  -c  Occupation avant CRITICAL, en % (défaut 95)
  -o  Mémoire partagée orpheline avant WARNING, en Mo (défaut 512)
AIDE
}

while getopts "w:c:o:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        o) orphelins="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical orphelins; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v ipcs >/dev/null 2>&1 || { echo "UNKNOWN - ipcs introuvable"; exit $UNKNOWN; }

prefixe="IPC System V"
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

read -r _ semmns _ semmni < /proc/sys/kernel/sem || { echo "UNKNOWN - ${prefixe} : limites du noyau illisibles"; exit $UNKNOWN; }
shmmni=$(cat /proc/sys/kernel/shmmni)
read -r jeux semaphores < <(awk 'NR > 1 { j++; n += $4 } END { print j + 0, n + 0 }' /proc/sysvipc/sem)
# Colonnes de /proc/sysvipc/shm : 4 = taille, 7 = processus attachés
read -r segments memoire abandonnes abandonnee < <(awk 'NR > 1 { s++; m += $4; if ($7 == 0) { a++; o += $4 } } END { printf "%d %d %d %d\n", s, m / 1048576, a, o / 1048576 }' /proc/sysvipc/shm)
pj=$((jeux * 100 / semmni)); ps=$((semaphores * 100 / semmns)); pm=$((segments * 100 / shmmni))
comparer "$pj" "$seuil_warning" "$seuil_critical" "${jeux} jeu(x) de sémaphores sur ${semmni}"
comparer "$ps" "$seuil_warning" "$seuil_critical" "${semaphores} sémaphore(s) sur ${semmns}"
comparer "$pm" "$seuil_warning" "$seuil_critical" "${segments} segment(s) de mémoire partagée sur ${shmmni}"
comparer "$abandonnee" "$orphelins" "" "${abandonnes} segment(s) orphelin(s), ${abandonnee} Mo (ipcs -m, puis ipcrm)"
mesure jeux_semaphores "$jeux"
mesure occupation_semaphores "$(( pj > ps ? pj : ps ))" "%" "$seuil_warning" "$seuil_critical"
mesure segments "$segments"
mesure memoire_partagee "$memoire" "Mo"
mesure memoire_orpheline "$abandonnee" "Mo" "$orphelins"
conclure "${jeux} jeu(x) de sémaphores sur ${semmni}, ${segments} segment(s) partagés (${memoire} Mo) dont ${abandonnes} orphelin(s)"
