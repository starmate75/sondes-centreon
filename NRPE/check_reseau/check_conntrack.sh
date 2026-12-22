#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_conntrack.sh
# Description : Mesure la table de suivi des connexions du noyau (conntrack) :
#               remplissage et paquets jetés quand elle est pleine
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_conntrack.sh [-w <n>] [-c <n>] [-f <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « nf_conntrack: table full, dropping packet » : les connexions établies
# continuent, les nouvelles échouent une fois sur deux, et rien d'autre ne
# l'explique. Passerelles, nœuds Kubernetes et serveurs web derrière un
# pare-feu y sont tous exposés. La limite dépend de la mémoire au démarrage, et
# personne ne l'a jamais choisie. check_limites_systeme.sh en mesure le
# remplissage ; ici, s'ajoutent les connexions jetées et leur première source.
#
# Contrôles :
#   - remplissage ≥ -w / -c % (défaut 70 / 90)
#   - paquets jetés ou insertions en échec sur -f minutes → CRITICAL
#   - module non chargé : OK, signalé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Passerelle très sollicitée :
#   ./check_conntrack.sh -w 60 -c 80 -f 5
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_conntrack]=/usr/lib/nagios/plugins/check_conntrack.sh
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

  -w  Remplissage avant WARNING, en % (défaut 70)
  -c  Remplissage avant CRITICAL, en % (défaut 90)
  -f  Période examinée pour les paquets jetés, en minutes (défaut 15)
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

prefixe="Suivi des connexions"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_conntrack_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

[[ -r /proc/sys/net/netfilter/nf_conntrack_max ]] || conclure "suivi des connexions inactif sur cette machine"
limite=$(< /proc/sys/net/netfilter/nf_conntrack_max); nombre=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
[[ -n "$nombre" ]] || { echo "UNKNOWN - ${prefixe} : compteur illisible"; exit $UNKNOWN; }
part=$(( limite > 0 ? nombre * 100 / limite : 0 ))
comparer "$part" "$seuil_warning" "$seuil_critical" "${nombre} connexions suivies pour ${limite} au plus (${part} %)"
if [[ -r /proc/net/stat/nf_conntrack ]]; then
    # Une ligne par cœur, en hexadécimal ; les colonnes ont changé de place selon les noyaux
    entetes=$(head -n 1 /proc/net/stat/nf_conntrack); jetes=0; colonnes=()
    i=0; for nom in $entetes; do [[ "$nom" == "drop" || "$nom" == "early_drop" || "$nom" == "insert_failed" ]] && colonnes+=("$i"); i=$((i + 1)); done
    declare -A sommes=(); noms_colonnes=(); read -r -a noms_colonnes <<< "$entetes"
    while read -r -a valeurs; do for i in "${colonnes[@]}"; do sommes[${noms_colonnes[$i]}]=$(( ${sommes[${noms_colonnes[$i]}]:-0} + 16#${valeurs[$i]} )); done; done < <(tail -n +2 /proc/net/stat/nf_conntrack)
    hausse_de jetes "$(( ${sommes[drop]:-0} + ${sommes[early_drop]:-0} ))"; jetes=$hausse
    hausse_de echecs "${sommes[insert_failed]:-0}"; echecs=$hausse
    (( jetes > 0 )) && signaler $CRITICAL "${jetes} connexion(s) jetée(s) en ${fenetre} min, table saturée"
    # Une insertion ratée sans saturation vient d'une collision, fréquente en DNS derrière un NAT
    (( echecs > 0 && part >= 90 )) && signaler $CRITICAL "${echecs} connexion(s) refusée(s) en ${fenetre} min"
    enregistrer
    mesure connexions_jetees "$jetes" "" "" 1
    mesure insertions_en_echec "$echecs"
fi
# Au-delà du seuil, désigner la machine qui en ouvre le plus
if (( etat != OK )) && [[ -r /proc/net/nf_conntrack ]]; then
    read -r n source < <(grep -oE -m 200000 'src=[^ ]+' /proc/net/nf_conntrack | awk 'NR % 2' | sort | uniq -c | sort -rn | head -n 1 | sed 's/src=//')
    [[ -n "${source:-}" ]] && signaler $WARNING "première source ${source} (${n} connexions)"
fi
mesure connexions "$nombre" "" "$((limite * ${seuil_warning%.*} / 100))" "$((limite * ${seuil_critical%.*} / 100))"
mesure remplissage "$part" "%" "$seuil_warning" "$seuil_critical"
conclure "${nombre} connexions suivies sur ${limite} (${part} %)"
