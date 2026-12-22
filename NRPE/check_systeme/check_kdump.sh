#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kdump.sh
# Description : Vérifie que la machine saura garder une trace d'un plantage du
#               noyau (kdump armé, mémoire réservée), et signale les dumps
#               récents
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kdump.sh [-d <valeur>] [-j <n>] [-m <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Kdump se désarme sans bruit : crashkernel= perdu dans une régénération de
# GRUB, image non reconstruite après un changement de noyau, disque plein. On
# s'en aperçoit le jour du plantage, quand il n'y a rien à analyser.
#
# Contrôles :
#   - aucune mémoire réservée (crashkernel=) ou noyau de secours non chargé →
#     CRITICAL
#   - dump de moins de -j jours (défaut 7) → CRITICAL : le noyau a planté
#   - espace libre sous -m Go (défaut 2) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Dumps sur un volume dédié :
#   ./check_kdump.sh -d /srv/crash -m 20
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kdump]=/usr/lib/nagios/plugins/check_kdump.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

dossier="/var/crash"
jours=7
libre_exige=2

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoire des dumps (défaut /var/crash)
  -j  Un dump plus récent que N jours est signalé (défaut 7)
  -m  Espace libre exigé dans ce répertoire, en Go (défaut 2)
AIDE
}

while getopts "d:j:m:h" opt; do
    case $opt in
        d) dossier="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        m) libre_exige="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours libre_exige; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Kdump"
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

[[ -r /sys/kernel/kexec_crash_loaded ]] || { echo "UNKNOWN - ${prefixe} : ce noyau ne connaît pas kexec"; exit $UNKNOWN; }
reservee=$(cat /sys/kernel/kexec_crash_size 2>/dev/null); charge=$(cat /sys/kernel/kexec_crash_loaded)
if (( ${reservee:-0} == 0 )); then signaler $CRITICAL "aucune mémoire réservée au démarrage (crashkernel= absent)"
elif (( charge == 0 )); then signaler $CRITICAL "noyau de secours non chargé (service kdump arrêté ou en échec)"; fi
recents=0; libre=0
if [[ -d "$dossier" ]]; then
    [[ -r "$dossier" && -x "$dossier" ]] || { echo "UNKNOWN - ${prefixe} : ${dossier} illisible par $(id -un)"; exit $UNKNOWN; }
    while IFS= read -r dump; do
        recents=$((recents + 1))
        signaler $CRITICAL "le noyau a planté le $(date -r "$dump" '+%d/%m/%Y à %H h %M') (${dump})"
    done < <(find "$dossier" -mindepth 1 -maxdepth 3 -type f \( -name 'vmcore*' -o -name 'dump.*' \) ! -name '*dmesg*' -mtime -"${jours%.*}" 2>/dev/null | sort -r | head -5)
fi
# Le répertoire peut ne pas exister encore : mesurer son plus proche parent
parent=$dossier; while [[ ! -d "$parent" ]]; do parent=$(dirname "$parent"); done
libre=$(df -Pk "$parent" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1048576 }')
LC_ALL=C awk -v l="${libre:-0}" -v m="$libre_exige" 'BEGIN { exit !(l < m) }' && signaler $WARNING "${libre} Go libres dans ${parent}, un dump risque d'être tronqué"
mesure memoire_reservee "$(( ${reservee:-0} / 1048576 ))" "Mo"
mesure noyau_charge "$charge"
mesure dumps_recents "$recents" "" "" 1
mesure espace_libre "${libre:-0}" "Go"
conclure "armé, $(( ${reservee:-0} / 1048576 )) Mo réservés, aucun dump depuis ${jours} j, ${libre} Go libres"
