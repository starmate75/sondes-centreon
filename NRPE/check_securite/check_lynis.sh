#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_lynis.sh
# Description : Suit la note de durcissement donnée par Lynis et ses
#               avertissements, à partir du dernier audit effectué
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_lynis.sh [-r <valeur>] [-w <n>] [-c <n>] [-a <n>]
#               [-j <n>] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La sonde lit le rapport du dernier audit, à lancer par une tâche planifiée :
# lynis audit system --cronjob. La note seule compte peu ; sa baisse d'un mois
# sur l'autre dit que quelque chose a été ouvert.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - note ≤ -w / -c (défaut 65 / 50)
#   - avertissements ≥ -a (défaut 1) → WARNING, avec leur texte
#   - audit plus vieux que -j jours (défaut 35), inachevé ou absent → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Accepter un avertissement connu :
#   ./check_lynis.sh -E 'MAIL-8818'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_lynis]=/usr/bin/sudo /usr/lib/nagios/plugins/check_lynis.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

rapport="/var/log/lynis-report.dat"
seuil_warning=65
seuil_critical=50
avertissements=1
jours=35
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Rapport de Lynis (défaut /var/log/lynis-report.dat)
  -w  Note avant WARNING, sur 100 (défaut 65)
  -c  Note avant CRITICAL, sur 100 (défaut 50)
  -a  Avertissements avant WARNING (défaut 1)
  -j  Âge maximum de l'audit, en jours (défaut 35)
  -E  Expression régulière des avertissements à ignorer (code ou texte)
AIDE
}

while getopts "r:w:c:a:j:E:h" opt; do
    case $opt in
        r) rapport="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) avertissements="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical avertissements jours; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Audit Lynis"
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
[[ -s "$rapport" ]] || { signaler $CRITICAL "aucun audit (${rapport} absent) : lynis audit system --cronjob"; conclure ""; }
lire() { sed -nE "s/^$1=//p" "$rapport" | tail -n 1; }
note=$(lire hardening_index); fin=$(lire report_datetime_end); suggestions=$(grep -c '^suggestion\[\]=' "$rapport")
[[ "$note" =~ ^[0-9]+$ ]] || { signaler $CRITICAL "dernier audit inachevé (aucune note)"; conclure ""; }
age=$(( ($(date +%s) - $(date -d "$fin" +%s 2>/dev/null || stat -c %Y "$rapport")) / 86400 ))
comparer "$age" "" "$jours" "dernier audit il y a ${age} j"
(( note <= ${seuil_critical%.*} )) && signaler $CRITICAL "note de ${note} sur 100"
(( note > ${seuil_critical%.*} && note <= ${seuil_warning%.*} )) && signaler $WARNING "note de ${note} sur 100"
liste=$(sed -nE 's/^warning\[\]=([^|]*)\|([^|]*)\|.*/\1 : \2/p' "$rapport"); [[ -n "$exclusion" ]] && liste=$(grep -vE -- "$exclusion" <<< "$liste")
nombre=$(grep -c . <<< "$liste")
comparer "$nombre" "$avertissements" "" "${nombre} avertissement(s) : $(head -n 3 <<< "$liste" | paste -sd'~' | sed 's/~/, /g')"
mesure note "$note" "" "${seuil_warning}:" "${seuil_critical}:"
mesure avertissements "$nombre" "" "$avertissements"
mesure suggestions "$suggestions"
mesure age_audit "$age" "j" "" "$jours"
conclure "note de ${note} sur 100, ${suggestions} suggestion(s), audit d'il y a ${age} j"
