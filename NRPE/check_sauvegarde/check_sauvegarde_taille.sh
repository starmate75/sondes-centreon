#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_taille.sh
# Description : Compare la taille de la dernière sauvegarde aux précédentes,
#               pour repérer celle qui s'est vidée ou a doublé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sauvegarde_taille.sh [-d <valeur>] [-n <n>] [-w <n>]
#               [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La sauvegarde est faite, récente et sans erreur, mais le partage qu'elle
# copie n'était pas monté. Sa taille le dit tout de suite. La comparaison se
# fait avec la médiane : une seule sauvegarde anormale ne fausse pas la
# référence.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# sauvegardes
#
# Contrôles :
#   - baisse ≥ -w / -c % par rapport à la médiane des -n précédentes (défaut 30
#     / 60 %, 7 sauvegardes)
#   - hausse ≥ -w % → WARNING
#   - moins de trois sauvegardes → UNKNOWN : rien à comparer
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Complètes hebdomadaires :
#   ./check_sauvegarde_taille.sh -d '/srv/sauvegardes/complete-*.tar' -n 4 -w 20
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_sauvegarde_taille]=/usr/bin/sudo /usr/lib/nagios/plugins/check_sauvegarde_taille.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
reference=7
seuil_warning=30
seuil_critical=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Sauvegardes, motif accepté entre apostrophes ; fichiers ou répertoires
      (obligatoire)
  -n  Sauvegardes précédentes prises en référence (défaut 7)
  -w  Écart avec la médiane avant WARNING, en % (défaut 30)
  -c  Baisse par rapport à la médiane avant CRITICAL, en % (défaut 60)
AIDE
}

while getopts "d:n:w:c:h" opt; do
    case $opt in
        d) motif="$OPTARG" ;;
        n) reference="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in reference seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Taille de sauvegarde"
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
[[ -n "$motif" ]] || { echo "UNKNOWN - ${prefixe} : préciser les sauvegardes avec -d"; exit $UNKNOWN; }
liste=$(compgen -G "$motif" | grep -vE '\.(sha256|sha512|md5|asc|sig|log)$' | xargs -r -d '\n' ls -td 2>/dev/null | head -n $((${reference%.*} + 1)))
total=$(grep -c . <<< "$liste")
(( total == 0 )) && { signaler $CRITICAL "aucune sauvegarde (${motif})"; conclure ""; }
(( total >= 3 )) || { echo "UNKNOWN - ${prefixe} : ${total} sauvegarde(s) seulement, rien à comparer"; exit $UNKNOWN; }
tailles=$(while IFS= read -r f; do if [[ -d "$f" ]]; then t=$(du -sk "$f" 2>/dev/null | cut -f1); echo $((${t:-0} * 1024)); else stat -c %s "$f"; fi; done <<< "$liste")
derniere=$(head -n 1 <<< "$tailles")
mediane=$(tail -n +2 <<< "$tailles" | sort -n | awk '{ v[NR] = $1 } END { printf "%.0f", (NR % 2 ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2) }')
(( mediane > 0 )) || { signaler $CRITICAL "les sauvegardes précédentes sont vides"; conclure ""; }
ecart=$(( (derniere - mediane) * 100 / mediane )); nom=$(basename "$(head -n 1 <<< "$liste")")
if (( ecart < 0 )); then comparer "$((-ecart))" "$seuil_warning" "$seuil_critical" "${nom} : $(octets "$derniere"), ${ecart#-} % de moins que d'habitude ($(octets "$mediane"))"
else comparer "$ecart" "$seuil_warning" "" "${nom} : $(octets "$derniere"), ${ecart} % de plus que d'habitude ($(octets "$mediane"))"; fi
mesure taille "$((derniere / 1048576))" "Mo"
mesure mediane "$((mediane / 1048576))" "Mo"
mesure ecart "${ecart#-}" "%" "$seuil_warning" "$seuil_critical"
conclure "$(octets "$derniere") pour une médiane de $(octets "$mediane") sur $((total - 1)) sauvegarde(s), écart de ${ecart} %"
