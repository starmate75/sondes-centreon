#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_incus_stockage.sh
# Description : Surveille les réserves de stockage Incus ou LXD : espace et
#               inodes occupés, réserve indisponible après un redémarrage
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_incus_stockage.sh [-w <n>] [-c <n>] [-E <valeur>]
#               [-o <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une réserve ZFS, Btrfs ou LVM fine vit souvent dans un fichier image de
# taille fixe : elle peut être pleine alors que df montre un disque hôte à
# moitié vide. Les instances passent alors en lecture seule ou se corrompent.
#
# Droits : groupe incus-admin (lxd pour LXD), ou exécution par sudo.
#
# Contrôles :
#   - espace ou inodes d'une réserve ≥ -w / -c (défaut 80 / 90 %)
#   - réserve hors de l'état Created → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer la réserve d'essai :
#   ./check_incus_stockage.sh -E '^essai$'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_incus_stockage]=/usr/lib/nagios/plugins/check_incus_stockage.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=80
seuil_critical=90
exclusion=""
client=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Occupation avant WARNING, en % (défaut 80)
  -c  Occupation avant CRITICAL, en % (défaut 90)
  -E  Expression régulière des réserves à ignorer
  -o  Commande à utiliser : incus ou lxc (défaut : la première trouvée)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "w:c:E:o:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        o) client="$OPTARG" ;;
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
for outil in jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Stockage Incus"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

if [[ -z "$client" ]]; then command -v incus >/dev/null 2>&1 && client=incus || client=lxc; fi
command -v "$client" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : ni incus ni lxc sur cette machine"; exit $UNKNOWN; }
donnees=$(timeout "$delai" "$client" storage list --format json 2>&1)
if ! jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1; then
    donnees=$(tail -1 <<< "$donnees" | tr '|' '/' | cut -c1-140)
    grep -qiE 'permission|forbidden|not authorized' <<< "$donnees" && { echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon (${donnees})"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : démon injoignable (${donnees:-délai de ${delai} s dépassé})"; exit $CRITICAL
fi
total=0; maximum=0
while IFS="$SEP" read -r nom pilote statut; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ -z "$statut" || "$statut" == "Created" ]] || { signaler $CRITICAL "réserve ${nom} (${pilote}) : ${statut}"; continue; }
    ressources=$(timeout "$delai" "$client" query "/1.0/storage-pools/${nom}/resources" 2>/dev/null)
    IFS="$SEP" read -r part part_inodes utilise capacite < <(jq -r '[(if (.space.total // 0) > 0 then ((.space.used // 0) * 100 / .space.total | floor) else -1 end), (if (.inodes.total // 0) > 0 then ((.inodes.used // 0) * 100 / .inodes.total | floor) else 0 end), (.space.used // 0), (.space.total // 0)] | map(tostring) | join("\u001f")' <<< "${ressources:-null}")
    wait $! || lecture_ratee
    (( part < 0 )) && { signaler $UNKNOWN "réserve ${nom} (${pilote}) : occupation illisible"; continue; }
    (( part > maximum )) && maximum=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "réserve ${nom} (${pilote}) à ${part} % ($(octets "$utilise") sur $(octets "$capacite"))"
    comparer "$part_inodes" "$seuil_warning" "$seuil_critical" "réserve ${nom} (${pilote}) : inodes à ${part_inodes} %"
done < <(jq -r '.[] | [.name, .driver, (.status // "")] | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune réserve"; exit $UNKNOWN; }
mesure reserves "$total"
mesure occupation_maximale "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} réserve(s), la plus remplie à ${maximum} %"
