#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_table_voisins.sh
# Description : Mesure la table des voisins du noyau (ARP et NDP) : remplissage
#               et débordements, qui rendent des machines injoignables au
#               hasard
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_table_voisins.sh [-w <n>] [-c <n>] [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « neighbour: arp_cache: neighbor table overflow! » : le noyau ne retient que
# 1 024 voisins par défaut. Sur un réseau à plat, un hyperviseur ou un nœud
# Kubernetes, on y arrive ; des machines deviennent alors injoignables, jamais
# les mêmes, et un second ping répond.
#
# Contrôles :
#   - voisins connus ≥ -w / -c % de la limite gc_thresh3 (défaut 70 / 90), en
#     IPv4 et en IPv6
#   - débordements de la table sur -f minutes → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud d'un grand réseau à plat :
#   ./check_table_voisins.sh -w 50 -c 75
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_table_voisins]=/usr/lib/nagios/plugins/check_table_voisins.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=70
seuil_critical=90
fenetre=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Remplissage avant WARNING, en % de gc_thresh3 (défaut 70)
  -c  Remplissage avant CRITICAL, en % de gc_thresh3 (défaut 90)
  -f  Période examinée pour les débordements, en minutes (défaut 15)
AIDE
}

while getopts "w:c:f:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Table des voisins"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_table_voisins_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

detail=""
for famille in "arp_cache ipv4 IPv4" "ndisc_cache ipv6 IPv6"; do
    IFS=' ' read -r fichier version nom <<< "$famille"
    [[ -r "/proc/net/stat/${fichier}" && -r "/proc/sys/net/${version}/neigh/default/gc_thresh3" ]] || continue
    limite=$(< "/proc/sys/net/${version}/neigh/default/gc_thresh3")
    # Une ligne par cœur, en hexadécimal ; la première colonne est la même partout
    colonne=$(head -n 1 "/proc/net/stat/${fichier}" | tr -s ' \t' '\n' | grep . | grep -n '^table_fulls$' | cut -d: -f1); entrees=0; debordes=0
    while read -r -a v; do entrees=$((16#${v[0]})); [[ -n "$colonne" ]] && debordes=$((debordes + 16#${v[$((colonne - 1))]})); done < <(tail -n +2 "/proc/net/stat/${fichier}")
    part=$(( limite > 0 ? entrees * 100 / limite : 0 ))
    comparer "$part" "$seuil_warning" "$seuil_critical" "${entrees} voisins ${nom} pour ${limite} au plus (${part} %)"
    hausse_de "$fichier" "$debordes"; (( hausse > 0 )) && signaler $CRITICAL "table ${nom} saturée ${hausse} fois en ${fenetre} min, voisins oubliés"
    mesure "voisins_${version}" "$entrees" "" "$((limite * ${seuil_warning%.*} / 100))" "$((limite * ${seuil_critical%.*} / 100))"
    detail+="${detail:+, }${entrees} voisin(s) ${nom} sur ${limite}"
done
[[ -n "$detail" ]] || { echo "UNKNOWN - ${prefixe} : /proc/net/stat/arp_cache illisible"; exit $UNKNOWN; }
enregistrer
conclure "$detail"
