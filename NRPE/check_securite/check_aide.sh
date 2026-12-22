#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_aide.sh
# Description : Vérifie qu'AIDE contrôle vraiment les fichiers du système :
#               base présente, dernier contrôle récent et nombre d'écarts
#               trouvés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_aide.sh [-r <valeur>] [-b <valeur>] [-H <n>] [-w <n>]
#               [-c <n>] [-j <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La sonde lit le rapport, elle ne lance pas le contrôle, qui relit tout le
# disque. Sur RHEL, aucun contrôle n'est programmé à l'installation. Et la
# base, restée sur la machine qu'elle surveille, est la première chose qu'un
# intrus remplace.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - base absente → CRITICAL ; rapport absent ou plus vieux que -H heures
#     (défaut 48) → CRITICAL
#   - écarts ≥ -w / -c (défaut 1 / 50)
#   - contrôle inachevé ou en erreur → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle hebdomadaire :
#   ./check_aide.sh -H 180 -c 200
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_aide]=/usr/bin/sudo /usr/lib/nagios/plugins/check_aide.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

rapport="/var/log/aide/aide.log"
base=""
age=48
seuil_warning=1
seuil_critical=50
jours=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Rapport du dernier contrôle (défaut /var/log/aide/aide.log)
  -b  Base de référence (défaut : /var/lib/aide/aide.db ou aide.db.gz)
  -H  Âge maximum du dernier contrôle, en heures (défaut 48)
  -w  Fichiers ajoutés, retirés ou modifiés avant WARNING (défaut 1)
  -c  Fichiers ajoutés, retirés ou modifiés avant CRITICAL (défaut 50)
  -j  Âge de la base de référence avant WARNING, en jours (facultatif)
AIDE
}

while getopts "r:b:H:w:c:j:h" opt; do
    case $opt in
        r) rapport="$OPTARG" ;;
        b) base="$OPTARG" ;;
        H) age="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age seuil_warning seuil_critical jours; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="AIDE"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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
if [[ -z "$base" ]]; then for f in /var/lib/aide/aide.db /var/lib/aide/aide.db.gz; do [[ -s "$f" ]] && base=$f; done; fi
[[ -n "$base" && -s "$base" ]] || { signaler $CRITICAL "aucune base de référence (aide --init, puis renommer aide.db.new)"; conclure ""; }
age_base=$(( ($(date +%s) - $(stat -c %Y "$base")) / 86400 ))
[[ -n "$jours" ]] && comparer "$age_base" "$jours" "" "base de référence vieille de ${age_base} j"
[[ -s "$rapport" ]] || { signaler $CRITICAL "aucun rapport (${rapport}) : contrôle jamais programmé"; conclure ""; }
age_h=$(( ($(date +%s) - $(stat -c %Y "$rapport")) / 3600 ))
(( age_h >= ${age%.*} )) && signaler $CRITICAL "dernier contrôle il y a $(duree $((age_h * 3600)))"
# Le rapport s'allonge à chaque passage : seul le dernier compte
dernier=$(awk '/^Start timestamp:/ { t = "" } { t = t $0 "\n" } END { printf "%s", t }' "$rapport")
nombre() { sed -nE "s/^ *$1( entries)?:[[:space:]]*([0-9]+).*/\2/p" <<< "$dernier" | head -n 1; }
ajoutes=$(nombre Added); retires=$(nombre Removed); modifies=$(nombre Changed)
ecarts=$(( ${ajoutes:-0} + ${retires:-0} + ${modifies:-0} ))
if grep -q 'NO differences' <<< "$dernier"; then ecarts=0
elif [[ -z "${ajoutes}${retires}${modifies}" ]]; then signaler $CRITICAL "contrôle inachevé : $(grep -iE 'error|erreur' <<< "$dernier" | head -n 1 | cut -c1-140)"; fi
exemples=$(sed -nE 's/^[a-z][^:]*[+.<>=!-][^:]*: (\/.*)$/\1/p' <<< "$dernier" | head -n 3 | paste -sd, | sed 's/,/, /g')
comparer "$ecarts" "$seuil_warning" "$seuil_critical" "${ecarts} écart(s) : ${ajoutes:-0} ajouté(s), ${retires:-0} retiré(s), ${modifies:-0} modifié(s)${exemples:+ (${exemples})}"
mesure ecarts "$ecarts" "" "$seuil_warning" "$seuil_critical"
mesure age_controle "$age_h" "h" "" "$age"
mesure age_base "$age_base" "j" "$jours"
conclure "aucun écart, contrôle d'il y a ${age_h} h, base de ${age_base} j"
