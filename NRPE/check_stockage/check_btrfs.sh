#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_btrfs.sh
# Description : Surveille les volumes Btrfs : erreurs par disque, disque
#               manquant, espace réellement allouable et profils mélangés après
#               un ajout de disque
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_btrfs.sh [-p <valeur>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Btrfs peut refuser d'écrire avec 20 % de libre selon df : tout l'espace est
# déjà alloué en blocs de données, et il n'en reste plus pour les métadonnées.
# Il corrige aussi les erreurs de lecture en silence quand il a une copie :
# seul son compteur les raconte.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - erreurs d'écriture, de lecture, de corruption ou de génération sur un
#     disque → CRITICAL (btrfs device stats -z pour repartir de zéro)
#   - disque manquant → CRITICAL
#   - occupation ≥ -w / -c % (défaut 85 / 95), ou métadonnées pleines sans plus
#     rien à allouer → CRITICAL
#   - profils mélangés (single et RAID1) → WARNING : une partie des données
#     n'est pas redondante
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un seul volume :
#   ./check_btrfs.sh -p /srv/donnees -w 80 -c 90
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_btrfs]=/usr/bin/sudo /usr/lib/nagios/plugins/check_btrfs.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

points=""
seuil_warning=85
seuil_critical=95
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Points de montage, séparés par des virgules (défaut : tous les volumes
      Btrfs montés)
  -w  Occupation avant WARNING, en % (défaut 85)
  -c  Occupation avant CRITICAL, en % (défaut 95)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:w:c:t:h" opt; do
    case $opt in
        p) points="$OPTARG" ;;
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
for outil in btrfs timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Btrfs"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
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
if [[ -n "$points" ]]; then mapfile -t volumes < <(tr ',' '\n' <<< "$points")
else mapfile -t volumes < <(findmnt -rn -t btrfs -o UUID,TARGET 2>/dev/null | awk '!vu[$1]++ { print $2 }'); fi
(( ${#volumes[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun volume Btrfs monté"; exit $UNKNOWN; }
total_erreurs=0; maximum=0
for v in "${volumes[@]}"; do
    [[ "$(findmnt -n -o FSTYPE -T "$v" 2>/dev/null)" == "btrfs" ]] || { signaler $CRITICAL "${v} : volume Btrfs non monté"; continue; }
    codes_admis="0|1"; executer stats btrfs device stats "$v"
    while read -r disque compteur valeur; do
        (( valeur > 0 )) || continue
        total_erreurs=$((total_erreurs + valeur)); signaler $CRITICAL "${v} : ${disque}, ${valeur} erreur(s) (${compteur})"
    done < <(sed -nE 's/^\[([^]]+)\]\.([a-z_]+) +([0-9]+)$/\1 \2 \3/p' <<< "$stats")
    codes_admis="0"; executer etendue btrfs filesystem usage -b "$v"
    grep -qE '^[[:space:]]+Device missing:[[:space:]]+[1-9]' <<< "$etendue" && signaler $CRITICAL "${v} : disque manquant"
    lire() { sed -nE "s/^[[:space:]]+$1:[[:space:]]+([0-9]+).*/\1/p" <<< "$etendue" | head -1; }
    taille=$(lire 'Device size'); non_alloue=$(lire 'Device unallocated'); utilise=$(lire 'Used'); libre=$(sed -nE 's/^[[:space:]]+Free \(estimated\):[[:space:]]+([0-9]+).*/\1/p' <<< "$etendue")
    ratio=$(sed -nE 's/^[[:space:]]+Data ratio:[[:space:]]+([0-9.]+).*/\1/p' <<< "$etendue")
    part=$(LC_ALL=C awk -v u="$utilise" -v l="$libre" -v r="${ratio:-1}" 'BEGIN { u /= (r > 0 ? r : 1); printf "%d", (u + l > 0 ? u * 100 / (u + l) : 0) }')
    (( part > maximum )) && maximum=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "${v} occupé à ${part} %"
    read -r meta_taille meta_utilise < <(sed -nE 's/^Metadata,[^:]*: *Size:([0-9]+), Used:([0-9]+).*/\1 \2/p' <<< "$etendue" | awk '{ a += $1; b += $2 } END { print a + 0, b + 0 }')
    (( meta_taille > 0 && meta_utilise * 100 / meta_taille >= 90 && non_alloue < 1073741824 && taille > 5368709120 )) && signaler $CRITICAL "${v} : métadonnées pleines à $((meta_utilise * 100 / meta_taille)) % et plus rien à allouer (btrfs balance start -dusage=20)"
    profils=$(sed -nE 's/^Data,([^:]+):.*/\1/p' <<< "$etendue" | sort -u | paste -sd+)
    [[ "$profils" == *+* ]] && signaler $WARNING "${v} : profils de données mélangés (${profils}), rééquilibrage à terminer"
done
mesure volumes "${#volumes[@]}"
mesure erreurs "$total_erreurs" "" "" 1
mesure occupation_maximale "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${#volumes[@]} volume(s), aucune erreur, occupation au plus de ${maximum} %"
