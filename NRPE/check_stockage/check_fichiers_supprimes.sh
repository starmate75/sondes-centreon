#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_fichiers_supprimes.sh
# Description : Mesure l'espace disque retenu par des fichiers supprimés mais
#               encore ouverts, invisible pour du et bien compté par df
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_fichiers_supprimes.sh [-w <n>] [-c <n>] [-E <valeur>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le disque est plein, du ne trouve rien, et quelqu'un vient d'effacer un
# journal de 40 Go que l'application écrit toujours. L'espace ne reviendra
# qu'au redémarrage du programme, ou en vidant /proc/<pid>/fd/<n>.
#
# Droits : root, donc sudo dans la commande NRPE ; sinon seuls les processus du
# compte sont examinés
#
# Contrôles :
#   - espace retenu ≥ -w / -c Go (défaut 1 / 10), avec le programme en cause
#   - fichiers en mémoire (tmpfs, memfd, mémoire partagée) : ignorés
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Base de données aux gros fichiers temporaires :
#   ./check_fichiers_supprimes.sh -E '^(mysqld|mariadbd)$' -w 5
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_fichiers_supprimes]=/usr/bin/sudo /usr/lib/nagios/plugins/check_fichiers_supprimes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=1
seuil_critical=10
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Espace retenu avant WARNING, en Go (défaut 1)
  -c  Espace retenu avant CRITICAL, en Go (défaut 10)
  -E  Expression régulière des programmes à ignorer
AIDE
}

while getopts "w:c:E:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Fichiers supprimés"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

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

exiger_root
releve=$(find /proc/[0-9]*/fd -maxdepth 1 -type l -lname '/* (deleted)' 2>/dev/null | while read -r lien; do
    # Taille occupée, périphérique et numéro : un fichier ouvert dix fois ne compte qu'une fois
    infos=$(stat -L -c '%b %B %d %i %h %F' "$lien" 2>/dev/null) || continue
    [[ "$infos" == *"regular"* || "$infos" == *"ordinaire"* ]] || continue
    cible=$(readlink "$lien"); [[ "$cible" =~ ^/(memfd:|dev/shm/|dev/zero|SYSV|run/|\[aio\]) ]] && continue
    read -r blocs unite disque numero _ <<< "$infos"
    [[ "$(stat -f -L -c %T "$lien" 2>/dev/null)" == "tmpfs" ]] && continue
    pid=$(cut -d/ -f3 <<< "$lien")
    printf '%s\t%s:%s\t%s\t%s\t%s\n' "$((blocs * unite))" "$disque" "$numero" "$(cat "/proc/${pid}/comm" 2>/dev/null)" "$pid" "${cible% (deleted)}"
done | sort -t$'\t' -k2,2 -u)
[[ -r /proc/1/fd ]] || { echo "UNKNOWN - ${prefixe} : descripteurs illisibles"; exit $UNKNOWN; }
[[ -n "$exclusion" ]] && releve=$(awk -F'\t' -v e="$exclusion" '$3 !~ e' <<< "$releve")
nombre=$(grep -c . <<< "$releve"); somme=$(awk -F'\t' '{ s += $1 } END { printf "%d", s }' <<< "$releve")
detail=$(sort -rn <<< "$releve" | head -3 | while IFS=$'\t' read -r t _ p pid f; do [[ -n "$p" ]] && printf '%s, ' "${p} (${pid}) ${f} $(octets "$t")"; done)
en_go=$(LC_ALL=C awk -v s="$somme" 'BEGIN { printf "%.2f", s / 1073741824 }')
comparer "$en_go" "$seuil_warning" "$seuil_critical" "$(octets "$somme") retenus par ${nombre} fichier(s) supprimé(s) : ${detail%, }"
mesure fichiers "$nombre"
mesure espace_retenu "$en_go" "Go" "$seuil_warning" "$seuil_critical"
conclure "${nombre} fichier(s) supprimé(s) encore ouvert(s), $(octets "$somme") retenus"
