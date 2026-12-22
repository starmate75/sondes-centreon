#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_retention.sh
# Description : Vérifie que les sauvegardes couvrent bien la durée promise :
#               profondeur, jours manquants et ménage des anciennes
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sauvegarde_retention.sh [-d <valeur>] [-j <n>] [-p <n>]
#               [-m <n>] [-x <n>] [-D] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « On garde trente jours » : jusqu'au jour où l'on cherche un fichier effacé
# il y a trois semaines, et où l'on découvre que le ménage ne garde que sept
# copies, ou qu'il en manque dix au milieu. À l'inverse, un ménage en panne
# finit par remplir le disque.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# sauvegardes
#
# Contrôles :
#   - sauvegarde la plus ancienne plus récente que -j jours (défaut 30) →
#     CRITICAL
#   - périodes sans sauvegarde > -m (défaut 0) → WARNING, avec les dates
#   - sauvegardes plus vieilles que -j + -x jours (défaut 44) → WARNING :
#     ménage en panne
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Hebdomadaires gardées un an :
#   ./check_sauvegarde_retention.sh -d '/srv/sauvegardes/hebdo-*' -j 364 -p 7
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_sauvegarde_retention]=/usr/bin/sudo /usr/lib/nagios/plugins/check_sauvegarde_retention.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
jours=30
periode=1
manques=0
excedent=14
date_nom=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Sauvegardes, motif accepté entre apostrophes ; fichiers ou répertoires
      (obligatoire)
  -j  Profondeur promise, en jours (défaut 30)
  -p  Une sauvegarde attendue tous les tant de jours (défaut 1)
  -m  Périodes manquantes tolérées (défaut 0)
  -x  Dépassement toléré avant WARNING, en jours (défaut 14)
  -D  Lire la date dans le nom du fichier (AAAA-MM-JJ ou AAAAMMJJ) plutôt que
      celle du système
AIDE
}

while getopts "d:j:p:m:x:Dh" opt; do
    case $opt in
        d) motif="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        p) periode="$OPTARG" ;;
        m) manques="$OPTARG" ;;
        x) excedent="$OPTARG" ;;
        D) date_nom=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours periode manques excedent; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Rétention"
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
[[ -n "$motif" ]] || { echo "UNKNOWN - ${prefixe} : préciser les sauvegardes avec -d"; exit $UNKNOWN; }
aujourdhui=$(( $(date -d "$(date +%F) 12:00" +%s) / 86400 ))
jours_presents=$(compgen -G "$motif" | grep -vE '\.(sha256|sha512|md5|asc|sig|log)$' | while IFS= read -r f; do
    if (( date_nom == 1 )); then
        j=$(basename "$f" | sed -nE 's/.*(20[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9]).*/\1-\2-\3/p'); [[ -n "$j" ]] || continue
    else j=$(date -r "$f" +%F); fi
    s=$(date -d "${j} 12:00" +%s 2>/dev/null) && echo $((s / 86400))
done | sort -n)
total=$(grep -c . <<< "$jours_presents")
(( total > 0 )) || { signaler $CRITICAL "aucune sauvegarde datée (${motif})"; conclure ""; }
doyenne=$(( aujourdhui - $(head -n 1 <<< "$jours_presents") )); derniere=$(( aujourdhui - $(tail -n 1 <<< "$jours_presents") ))
LC_ALL=C awk -v a="$doyenne" -v b="$jours" -v p="$periode" 'BEGIN { exit !(a < b - p) }' && signaler $CRITICAL "seulement ${doyenne} j de recul au lieu de ${jours}"
# La profondeur est découpée en périodes, de la plus récente à la plus ancienne
trous=$(awk -v a="$aujourdhui" -v j="${jours%.*}" -v p="${periode%.*}" -v d="$doyenne" 'BEGIN { if (p < 1) p = 1 } { v[int((a - $1) / p)] = 1 } END { m = (d < j ? d : j); for (i = 0; i < int(m / p); i++) if (!(i in v) && !(i == 0)) print a - (i + 1) * p + 1 }' <<< "$jours_presents")
nt=$(grep -c . <<< "$trous")
LC_ALL=C awk -v a="$derniere" -v p="$periode" 'BEGIN { exit !(a > p) }' && signaler $WARNING "dernière sauvegarde il y a ${derniere} j"
LC_ALL=C awk -v a="$nt" -v b="$manques" 'BEGIN { exit !(a > b) }' && signaler $WARNING "${nt} période(s) sans sauvegarde : $(head -n 4 <<< "$trous" | while read -r t; do date -u -d "@$((t * 86400))" +%d/%m; done | paste -sd, | sed 's/,/, /g')"
limite=$(( ${jours%.*} + ${excedent%.*} )); vieilles=$(awk -v a="$aujourdhui" -v l="$limite" 'a - $1 > l' <<< "$jours_presents" | grep -c .)
(( vieilles > 0 )) && signaler $WARNING "${vieilles} sauvegarde(s) de plus de ${limite} j : ménage en panne"
mesure sauvegardes "$total"
mesure profondeur "$doyenne" "j" "" "${jours}:"
mesure periodes_manquantes "$nt" "" "$manques"
mesure sauvegardes_perimees "$vieilles" "" 1
conclure "${total} sauvegarde(s) sur ${doyenne} j, ${nt} période(s) manquante(s)"
