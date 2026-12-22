#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bridage_cpu.sh
# Description : Détecte un processeur bridé par la chaleur ou par
#               l'alimentation, et une fréquence bloquée au minimum sous charge
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_bridage_cpu.sh [-f <n>] [-w <n>] [-c <n>] [-F <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un ventilateur encrassé ne fait pas tomber un serveur, il le rend deux fois
# plus lent. La température reste sous le seuil critique, justement parce que
# le processeur se bride. Une alimentation en panne, sur certains serveurs,
# fige même la fréquence à 800 MHz.
#
# Contrôles :
#   - bridages thermiques en -f minutes ≥ -w / -c (défaut 10 / 1000),
#     processeurs Intel
#   - charge > 50 % des cœurs et fréquence moyenne < -F % du nominal (défaut
#     50) → WARNING
#   - fréquence maximale abaissée sous celle du processeur → signalée dans la
#     sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Portable, où le bridage est courant :
#   ./check_bridage_cpu.sh -w 500 -c 20000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_bridage_cpu]=/usr/lib/nagios/plugins/check_bridage_cpu.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

fenetre=15
seuil_warning=10
seuil_critical=1000
frequence=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Période de comptage, en minutes (défaut 15)
  -w  Bridages thermiques sur la période avant WARNING (défaut 10)
  -c  Bridages thermiques sur la période avant CRITICAL (défaut 1000)
  -F  Fréquence moyenne sous charge avant WARNING, en % du nominal (défaut 50)
AIDE
}

while getopts "f:w:c:F:h" opt; do
    case $opt in
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) frequence="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning seuil_critical frequence; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Bridage processeur"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_bridage_cpu_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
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

racine=/sys/devices/system/cpu
coeurs=0; bridages=0; lus=0; somme=0; frequences=0; plafond=0; limite=0
for c in "${racine}"/cpu[0-9]*; do
    [[ -d "$c" ]] || continue
    coeurs=$((coeurs + 1))
    # Le compteur du boîtier est répété sur chaque cœur : seul celui du cœur est additionné
    if [[ -r "${c}/thermal_throttle/core_throttle_count" && "$(cut -d, -f1 "${c}/topology/thread_siblings_list" 2>/dev/null | cut -d- -f1)" == "${c##*cpu}" ]]; then
        lus=1; bridages=$((bridages + $(cat "${c}/thermal_throttle/core_throttle_count")))
    fi
    [[ -r "${c}/cpufreq/scaling_cur_freq" ]] || continue
    f=$(cat "${c}/cpufreq/scaling_cur_freq" 2>/dev/null); base=$(cat "${c}/cpufreq/base_frequency" 2>/dev/null || cat "${c}/cpufreq/cpuinfo_max_freq")
    haut=$(cat "${c}/cpufreq/scaling_max_freq"); materiel=$(cat "${c}/cpufreq/cpuinfo_max_freq")
    [[ "$f" =~ ^[0-9]+$ ]] || continue
    frequences=$((frequences + 1)); somme=$((somme + f)); plafond=$((plafond + base)); (( haut < materiel )) && limite=$((haut / 1000))
done
(( lus == 1 || frequences > 0 )) || { echo "UNKNOWN - ${prefixe} : ni compteur de bridage ni fréquence lisibles (machine virtuelle ?)"; exit $UNKNOWN; }
if (( lus == 1 )); then
    hausse_de bridages "$bridages"; enregistrer
    comparer "$hausse" "$seuil_warning" "$seuil_critical" "${hausse} bridage(s) thermique(s) en ${fenetre} min : refroidissement à vérifier"
    mesure bridages "$hausse" "" "$seuil_warning" "$seuil_critical"
fi
moyenne=0; part=0
if (( frequences > 0 )); then
    moyenne=$((somme / frequences / 1000)); part=$((somme * 100 / plafond))
    charge=$(LC_ALL=C awk -v n="$coeurs" '{ printf "%d", $1 * 100 / n }' /proc/loadavg)
    (( charge > 50 && part < ${frequence%.*} )) && signaler $WARNING "processeur à ${moyenne} MHz (${part} % du nominal) malgré une charge de ${charge} % : alimentation, chaleur ou profil d'énergie"
    mesure frequence_moyenne "$moyenne" "MHz"
fi
conclure "${coeurs} cœurs$( (( frequences > 0 )) && echo ", ${moyenne} MHz en moyenne")$( (( lus == 1 )) && echo ", ${bridages} bridage(s) depuis le démarrage")$( (( limite > 0 )) && echo ", fréquence plafonnée à ${limite} MHz")"
