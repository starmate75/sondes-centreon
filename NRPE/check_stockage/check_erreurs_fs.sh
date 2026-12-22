#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_erreurs_fs.sh
# Description : Signale les systèmes de fichiers ext4 et XFS que le noyau sait
#               abîmés, et ceux qui attendent une vérification
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_erreurs_fs.sh [-E <valeur>] [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# ext4 note dans son superbloc chaque incohérence rencontrée, avec sa date, et
# continue à fonctionner : l'erreur d'il y a six mois est toujours là. XFS
# préfère s'arrêter net, et toute lecture renvoie alors « Input/output error »
# sur un volume pourtant monté.
#
# Contrôles :
#   - ext4 : erreurs au superbloc → CRITICAL, avec leur nombre et la date de la
#     dernière
#   - XFS : arrêt forcé ou corruption au journal du noyau sur -f minutes →
#     CRITICAL
#   - volume qui ne répond plus à une lecture → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer un disque amovible :
#   ./check_erreurs_fs.sh -E '^/media/'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_erreurs_fs]=/usr/lib/nagios/plugins/check_erreurs_fs.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exclusion=""
fenetre=1440

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des points de montage à ignorer
  -f  Période d'examen du journal pour XFS, en minutes (défaut 1440)
AIDE
}

while getopts "E:f:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$fenetre" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour fenetre : ${fenetre}"; exit $UNKNOWN; }
command -v findmnt >/dev/null 2>&1 || { echo "UNKNOWN - findmnt introuvable"; exit $UNKNOWN; }

prefixe="Erreurs de fichiers"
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

total=0; abimes=0
while read -r source genre point; do
    [[ -z "$point" ]] && continue
    point=$(printf '%b' "$point")
    [[ -n "$exclusion" && "$point" =~ $exclusion ]] && continue
    total=$((total + 1)); nom=$(basename "$(readlink -f "$source")")
    lecture=$(timeout 5 stat -f "$point" 2>&1 >/dev/null) || { abimes=$((abimes + 1)); signaler $CRITICAL "${point} : illisible (${lecture##*: })"; continue; }
    if [[ "$genre" == ext* ]]; then
        chemin="/sys/fs/ext4/${nom}"
        [[ -r "${chemin}/errors_count" ]] || { signaler $UNKNOWN "${point} : compteur d'erreurs illisible"; continue; }
        nombre=$(cat "${chemin}/errors_count"); (( nombre > 0 )) || continue
        abimes=$((abimes + 1)); quand=$(cat "${chemin}/last_error_time" 2>/dev/null)
        signaler $CRITICAL "${point} (${nom}) : ${nombre} erreur(s), la dernière le $(date -d "@${quand:-0}" '+%d/%m/%Y à %H h %M'), e2fsck à prévoir"
    fi
done < <(findmnt -rn -t ext2,ext3,ext4,xfs -o SOURCE,FSTYPE,TARGET 2>/dev/null | sed 's/\[[^]]*\]//' | awk '!vu[$1]++')
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun volume ext4 ou XFS monté"; exit $UNKNOWN; }
if findmnt -rn -t xfs >/dev/null 2>&1; then
    if journal=$(journalctl -k --since "-${fenetre%.*} min" -o cat --no-pager 2>/dev/null) && [[ -n "$(journalctl -k -n 1 -o cat --no-pager 2>/dev/null)" ]]; then
        while read -r nom; do
            [[ -z "$nom" ]] && continue
            abimes=$((abimes + 1)); signaler $CRITICAL "XFS sur ${nom} : $(grep -F "XFS (${nom})" <<< "$journal" | grep -E 'orruption|hutdown|hutting down|I/O [Ee]rror' | tail -1 | sed 's/^XFS ([^)]*): //' | cut -c1-120)"
        done < <(grep -E '^XFS \(.*(orruption|hutdown|hutting down|metadata I/O error)' <<< "$journal" | sed -nE 's/^XFS \(([^)]+)\).*/\1/p' | sort -u)
    else signaler $UNKNOWN "journal du noyau illisible par $(id -un), volumes XFS non vérifiés (groupe systemd-journal)"; fi
fi
mesure volumes "$total"
mesure volumes_abimes "$abimes" "" "" 1
conclure "${total} volume(s) ext4 ou XFS, aucune erreur connue du noyau"
