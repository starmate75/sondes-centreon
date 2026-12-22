#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_suid.sh
# Description : Repère les programmes à droits élevés (SUID, SGID, capacités)
#               qui n'appartiennent à aucun paquet ou sont placés dans un
#               répertoire inscriptible
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_suid.sh [-E <valeur>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une copie de bash avec le bit SUID, cachée dans /var/tmp, rend root à qui la
# connaît. Les capacités (setcap) font la même chose sans bit visible, et ls ne
# les montre pas. Les programmes légitimes viennent d'un paquet ; les autres
# méritent une question.
#
# Seuls les disques locaux sont parcourus ; les couches de conteneurs sont
# ignorées.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - programme SUID, SGID ou à capacités dans /tmp, /var/tmp, /dev/shm ou
#     /home → CRITICAL
#   - programme sans paquet ≥ -w / -c (défaut 1 / aucun)
#   - interpréteur ou éditeur à droits élevés (bash, python, vim, find…) →
#     CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Logiciel installé à la main :
#   ./check_suid.sh -E '^/opt/exemple/'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_suid]=/usr/bin/sudo /usr/lib/nagios/plugins/check_suid.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exclusion=""
seuil_warning=1
seuil_critical=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des chemins à ignorer
  -w  Programmes sans paquet avant WARNING (défaut 1)
  -c  Programmes sans paquet avant CRITICAL (facultatif)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "E:w:c:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in getcap timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Programmes SUID"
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
mapfile -t racines < <(findmnt -rn -o TARGET,FSTYPE,OPTIONS 2>/dev/null | awk '$2 ~ /^(ext[234]|xfs|btrfs|zfs|f2fs|tmpfs)$/ && $3 !~ /nosuid/ && $1 !~ /^\/(proc|sys|run|snap|var\/lib\/(docker|containers|snapd))/ { print $1 }')
(( ${#racines[@]} > 0 )) || racines=(/)
liste=$( { timeout "$delai" find "${racines[@]}" -xdev \( -path /var/lib/docker -o -path /var/lib/containers -o -path /var/lib/snapd -o -path /proc -o -path /snap \) -prune -o -type f -perm /6000 -printf '%m %p\n' 2>/dev/null; (( $? == 124 )) && echo INTERROMPU INTERROMPU
    timeout "$delai" getcap -r /usr /opt /home /tmp /var/tmp /srv /root 2>/dev/null | sed -E 's/^(.*) (=? ?)?(cap_[^ ]*|=.*)$/\3 \1/;s/ =$//'; } | sort -u -k2)
grep -q '^INTERROMPU' <<< "$liste" && signaler $UNKNOWN "parcours interrompu après ${delai} s (augmenter -t)"
total=0; sans=0; noms_sans=""
while read -r droit chemin; do
    [[ -z "$chemin" ]] && continue
    [[ -n "$exclusion" && "$chemin" =~ $exclusion ]] && continue
    total=$((total + 1)); [[ "$droit" == cap_* ]] && genre="capacité ${droit}" || genre="droits ${droit}"
    [[ "$chemin" =~ ^(/tmp|/var/tmp|/dev/shm|/home)/ ]] && signaler $CRITICAL "${chemin} (${genre}) dans un répertoire inscriptible"
    [[ "${chemin##*/}" =~ ^(ba|da|z|k|tc|c)?sh$|^(python|perl|ruby|lua|node|php)[0-9.]*$|^(vim?|nano|less|more|find|awk|gawk|cp|mv|dd|tar|env|nmap|gdb|strace|docker)(\..*)?$ ]] && signaler $CRITICAL "${chemin} (${genre}) donne un accès root immédiat"
    if command -v dpkg-query >/dev/null 2>&1; then
        # /bin et /usr/bin sont le même répertoire, mais dpkg n'en connaît parfois qu'un
        dpkg-query -S "$chemin" >/dev/null 2>&1 || dpkg-query -S "${chemin#/usr}" >/dev/null 2>&1 || dpkg-query -S "/usr${chemin}" >/dev/null 2>&1
    else rpm -qf "$chemin" >/dev/null 2>&1; fi || { sans=$((sans + 1)); (( sans <= 5 )) && noms_sans+="${noms_sans:+, }${chemin}"; }
done <<< "$liste"
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun programme trouvé, parcours impossible"; exit $UNKNOWN; }
comparer "$sans" "$seuil_warning" "$seuil_critical" "${sans} programme(s) sans paquet : ${noms_sans}"
mesure programmes "$total"
mesure programmes_sans_paquet "$sans" "" "$seuil_warning" "$seuil_critical"
conclure "${total} programmes à droits élevés, tous issus d'un paquet"
