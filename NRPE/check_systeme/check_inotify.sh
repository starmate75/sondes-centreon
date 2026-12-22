#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_inotify.sh
# Description : Mesure l'usage des surveillances de fichiers inotify par compte
#               et nomme le programme qui en consomme le plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_inotify.sh [-w <n>] [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « No space left on device » avec un disque à moitié vide, « too many open
# files » avec des descripteurs à revendre : ce sont les limites d'inotify.
# Kubelet, Syncthing, les éditeurs de code et les conteneurs systemd les
# épuisent, et la limite vaut pour tout un compte.
#
# Droits : root, donc sudo dans la commande NRPE ; sinon seuls les processus du
# compte sont comptés
#
# Contrôles :
#   - instances ou surveillances d'un compte ≥ -w / -c % de sa limite (défaut
#     80 / 95)
#   - programme le plus gourmand donné dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud Kubernetes :
#   ./check_inotify.sh -w 70 -c 90
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_inotify]=/usr/bin/sudo /usr/lib/nagios/plugins/check_inotify.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=80
seuil_critical=95

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Occupation avant WARNING, en % (défaut 80)
  -c  Occupation avant CRITICAL, en % (défaut 95)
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

prefixe="Inotify"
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
instances_max=$(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null); veilles_max=$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null)
[[ -n "$instances_max" && -n "$veilles_max" ]] || { echo "UNKNOWN - ${prefixe} : ce noyau n'a pas inotify"; exit $UNKNOWN; }
# Une instance = un descripteur « anon_inode:inotify » ; ses surveillances sont les lignes de fdinfo
releve=$(find /proc/[0-9]*/fd -maxdepth 1 -lname 'anon_inode:*inotify*' 2>/dev/null | awk -F/ '{ print $3, $5 }' | while read -r pid fd; do
    compte=$(stat -c %U "/proc/${pid}" 2>/dev/null) || continue
    echo "${compte} $(tr ' ' '_' < "/proc/${pid}/comm" 2>/dev/null) $(grep -c '^inotify' "/proc/${pid}/fdinfo/${fd}" 2>/dev/null)"
done)
total=0; maximum_i=0; maximum_v=0; veilles_total=0
while read -r compte instances veilles; do
    [[ -z "$compte" ]] && continue
    total=$((total + instances)); veilles_total=$((veilles_total + veilles))
    pi=$((instances * 100 / instances_max)); pv=$((veilles * 100 / veilles_max))
    (( pi > maximum_i )) && maximum_i=$pi
    (( pv > maximum_v )) && maximum_v=$pv
    comparer "$pi" "$seuil_warning" "$seuil_critical" "compte ${compte} : ${instances} instance(s) sur ${instances_max}"
    comparer "$pv" "$seuil_warning" "$seuil_critical" "compte ${compte} : ${veilles} surveillance(s) sur ${veilles_max}"
done < <(awk '{ i[$1]++; v[$1] += $3 } END { for (c in i) print c, i[c], v[c] }' <<< "$releve" | sed '/^ /d')
gourmand=$(awk 'NF == 3 { i[$2]++; v[$2] += $3 } END { for (p in v) print v[p], i[p], p }' <<< "$releve" | sort -rn | awk 'NR == 1 { printf "%s (%d surveillances, %d instances)", $3, $1, $2 }')
(( ${#problemes[@]} > 0 )) && problemes[0]+=", principal consommateur : ${gourmand}"
mesure instances "$total"
mesure surveillances "$veilles_total"
mesure occupation_instances "$maximum_i" "%" "$seuil_warning" "$seuil_critical"
mesure occupation_surveillances "$maximum_v" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} instance(s), ${veilles_total} surveillance(s), occupation au plus de ${maximum_i} % et ${maximum_v} %, principal consommateur : ${gourmand:-aucun}"
