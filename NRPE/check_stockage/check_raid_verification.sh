#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_raid_verification.sh
# Description : Vérifie que les grappes RAID logicielles (md) sont relues
#               périodiquement, et que leurs disques portent bien les mêmes
#               données
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_raid_verification.sh [-w <n>] [-c <n>] [-m <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une grappe « clean » peut contenir un secteur illisible que personne n'a
# relu. On le découvre pendant la reconstruction, quand il n'y a plus d'autre
# copie. Debian et RHEL programment une vérification, mais elle disparaît avec
# un cron désactivé.
#
# La date vient du journal du noyau : une rétention plus courte que -w donne un
# UNKNOWN. RAID 0 et linéaire, sans redondance, sont ignorés.
#
# Contrôles :
#   - dernière vérification plus vieille que -w / -c jours (défaut 45 / 100)
#   - secteurs différents entre les disques > -m → WARNING en RAID 1 et 10,
#     CRITICAL en RAID 5 et 6
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Miroir qui porte du swap, où des écarts sont normaux :
#   ./check_raid_verification.sh -m 1024
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_raid_verification]=/usr/lib/nagios/plugins/check_raid_verification.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=45
seuil_critical=100
ecarts=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Âge de la vérification avant WARNING, en jours (défaut 45)
  -c  Âge de la vérification avant CRITICAL, en jours (défaut 100)
  -m  Secteurs différents tolérés (défaut 0)
AIDE
}

while getopts "w:c:m:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) ecarts="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical ecarts; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Vérification RAID"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

total=0; doyen=0; ecarts_max=0; encours=""
journalctl -k -n 1 -o cat --no-pager >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : journalctl indisponible"; exit $UNKNOWN; }
debut_journal=$(journalctl -o short-unix --no-pager 2>/dev/null | awk '$1 ~ /^[0-9.]+$/ { printf "%d", $1; exit }')
[[ -n "$debut_journal" ]] || { echo "UNKNOWN - ${prefixe} : journal illisible par $(id -un) (groupe systemd-journal)"; exit $UNKNOWN; }
journal=$(journalctl _TRANSPORT=kernel -o short-unix --no-pager -g 'md: md[0-9_a-z]+: (data-)?check done' 2>/dev/null)
for chemin in /sys/block/md*/md; do
    [[ -r "${chemin}/level" ]] || continue
    niveau=$(cat "${chemin}/level"); [[ "$niveau" =~ ^raid(1|4|5|6|10)$ ]] || continue
    nom=$(basename "$(dirname "$chemin")"); total=$((total + 1))
    ecart=$(cat "${chemin}/mismatch_cnt" 2>/dev/null); (( ${ecart:-0} > ecarts_max )) && ecarts_max=$ecart
    if LC_ALL=C awk -v e="${ecart:-0}" -v m="$ecarts" 'BEGIN { exit !(e > m) }'; then
        if [[ "$niveau" =~ ^raid(1|10)$ ]]; then signaler $WARNING "${nom} : ${ecart} secteur(s) différent(s) entre les disques du miroir"; else signaler $CRITICAL "${nom} (${niveau}) : ${ecart} secteur(s) à la parité fausse"; fi
    fi
    if [[ "$(cat "${chemin}/sync_action")" == "check" ]]; then encours+="${encours:+, }${nom} ($(awk '$2 == "/" { printf "%d", $1 * 100 / $3 }' "${chemin}/sync_completed" 2>/dev/null) %)"; continue; fi
    fin=$(grep -E "md: ${nom}: (data-)?check done" <<< "$journal" | tail -1 | cut -d. -f1)
    if [[ -n "$fin" ]]; then
        age=$(( ($(date +%s) - fin) / 86400 )); (( age > doyen )) && doyen=$age
        comparer "$age" "$seuil_warning" "$seuil_critical" "${nom} : vérifié il y a ${age} j"
    else
        recul=$(( ($(date +%s) - debut_journal) / 86400 )); (( recul > doyen )) && doyen=$recul
        if (( recul >= ${seuil_warning%.*} )); then comparer "$recul" "$seuil_warning" "$seuil_critical" "${nom} : aucune vérification en ${recul} j de journal"
        else signaler $UNKNOWN "${nom} : aucune vérification au journal, qui ne remonte qu'à ${recul} j"; fi
    fi
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune grappe redondante sur cette machine"; exit $UNKNOWN; }
mesure grappes "$total"
mesure age_maximal "$doyen" "j" "$seuil_warning" "$seuil_critical"
mesure secteurs_differents "$ecarts_max"
conclure "${total} grappe(s), dernière vérification il y a ${doyen} j au plus, copies identiques${encours:+, en cours : ${encours}}"
