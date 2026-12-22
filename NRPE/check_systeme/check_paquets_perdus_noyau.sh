#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_paquets_perdus_noyau.sh
# Description : Mesure les paquets réseau jetés par le noyau faute de temps
#               processeur (softnet), que l'interface ne compte pas
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_paquets_perdus_noyau.sh [-f <n>] [-w <n>] [-c <n>]
#               [-s <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La carte a bien reçu le paquet, le noyau l'a jeté : file d'attente pleine
# (net.core.netdev_max_backlog), ou toutes les interruptions servies par un
# seul cœur. Les compteurs de l'interface restent à zéro.
#
# Un traitement écourté (time_squeeze) n'a rien perdu, mais il annonce la
# saturation : net.core.netdev_budget est trop court.
#
# Contrôles :
#   - paquets jetés sur -f minutes ≥ -w / -c (défaut 1 / 1000)
#   - traitements écourtés ≥ -s (défaut 1000) → WARNING
#   - part du trafic traitée par le cœur le plus chargé : donnée dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Routeur à fort trafic :
#   ./check_paquets_perdus_noyau.sh -w 100 -c 10000 -s 20000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_paquets_perdus_noyau]=/usr/lib/nagios/plugins/check_paquets_perdus_noyau.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

fenetre=15
seuil_warning=1
seuil_critical=1000
serre=1000

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Période de comptage, en minutes (défaut 15)
  -w  Paquets jetés avant WARNING (défaut 1)
  -c  Paquets jetés avant CRITICAL (défaut 1000)
  -s  Traitements écourtés avant WARNING (défaut 1000)
AIDE
}

while getopts "f:w:c:s:h" opt; do
    case $opt in
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) serre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning seuil_critical serre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Softnet"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_paquets_perdus_noyau_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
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
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

[[ -r /proc/net/softnet_stat ]] || { echo "UNKNOWN - ${prefixe} : /proc/net/softnet_stat illisible"; exit $UNKNOWN; }
traites=0; jetes=0; ecourtes=0; coeurs=0; maximum=0
while read -r a b c _; do
    coeurs=$((coeurs + 1)); a=$((16#$a))
    traites=$((traites + a)); jetes=$((jetes + 16#$b)); ecourtes=$((ecourtes + 16#$c))
    (( a > maximum )) && maximum=$a
done < /proc/net/softnet_stat
hausse_de traites "$traites"; traites_h=$hausse
hausse_de jetes "$jetes"; jetes_h=$hausse
hausse_de ecourtes "$ecourtes"; ecourtes_h=$hausse
enregistrer
part=$(( traites > 0 ? maximum * 100 / traites : 0 ))
comparer "$jetes_h" "$seuil_warning" "$seuil_critical" "${jetes_h} paquet(s) jeté(s) par le noyau en ${fenetre} min"
comparer "$ecourtes_h" "$serre" "" "${ecourtes_h} traitement(s) écourté(s) en ${fenetre} min"
mesure paquets_traites "$traites_h"
mesure paquets_jetes "$jetes_h" "" "$seuil_warning" "$seuil_critical"
mesure traitements_ecourtes "$ecourtes_h" "" "$serre"
mesure part_du_coeur_le_plus_charge "$part" "%"
conclure "${traites_h} paquet(s) en ${fenetre} min, aucun jeté au-delà du seuil, cœur le plus chargé à ${part} % du trafic sur ${coeurs} cœur(s)"
