#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_batterie.sh
# Description : Surveille les batteries d'un portable ou d'un terminal Linux :
#               usure, charge restante, passage sur batterie
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_batterie.sh [-w <n>] [-c <n>] [-n <n>] [-S] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'usure se mesure : c'est le rapport entre la capacité actuelle et celle
# d'usine. Sous 70 %, une batterie de portable gonfle parfois avant de lâcher.
# Les batteries des souris et claviers sans fil sont écartées ; un onduleur se
# surveille avec check_onduleur_nut.sh.
#
# Contrôles :
#   - capacité ≤ -w / -c % de celle d'usine (défaut 70 / 50)
#   - charge ≤ -n % sur batterie (défaut 15) → CRITICAL
#   - avec -S, fonctionnement sur batterie → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Borne branchée en permanence :
#   ./check_batterie.sh -S
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_batterie]=/usr/lib/nagios/plugins/check_batterie.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=70
seuil_critical=50
niveau=15
secteur=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Capacité restante par rapport au neuf avant WARNING, en % (défaut 70)
  -c  Capacité restante par rapport au neuf avant CRITICAL, en % (défaut 50)
  -n  Charge sur batterie avant CRITICAL, en % (défaut 15)
  -S  Signaler tout fonctionnement sur batterie (poste qui doit rester branché)
AIDE
}

while getopts "w:c:n:Sh" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) niveau="$OPTARG" ;;
        S) secteur=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical niveau; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Batterie"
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

racine=/sys/class/power_supply
total=0; pire=100; charge_min=100
for b in "${racine}"/*; do
    [[ "$(cat "${b}/type" 2>/dev/null)" == "Battery" && "$(cat "${b}/scope" 2>/dev/null)" != "Device" ]] || continue
    [[ "$(cat "${b}/present" 2>/dev/null || echo 1)" == "1" ]] || continue
    total=$((total + 1)); nom=${b##*/}; situation=$(cat "${b}/status" 2>/dev/null)
    pleine=$(cat "${b}/energy_full" "${b}/charge_full" 2>/dev/null | head -n 1); usine=$(cat "${b}/energy_full_design" "${b}/charge_full_design" 2>/dev/null | head -n 1)
    charge=$(cat "${b}/capacity" 2>/dev/null); cycles=$(cat "${b}/cycle_count" 2>/dev/null)
    [[ -n "$charge" ]] && (( charge < charge_min )) && charge_min=$charge
    if (( ${usine:-0} > 0 && ${pleine:-0} > 0 )); then
        sante=$((pleine * 100 / usine)); (( sante > 100 )) && sante=100; (( sante < pire )) && pire=$sante
        texte="${nom} usée : ${sante} % de sa capacité d'usine$( (( ${cycles:-0} > 0 )) && echo ", ${cycles} cycles")"
        if (( sante <= ${seuil_critical%.*} )); then signaler $CRITICAL "$texte"; elif (( sante <= ${seuil_warning%.*} )); then signaler $WARNING "$texte"; fi
    else signaler $UNKNOWN "${nom} : usure non communiquée"; fi
    if [[ "$situation" == "Discharging" ]]; then
        (( ${charge:-100} <= ${niveau%.*} )) && signaler $CRITICAL "${nom} : ${charge} % de charge, sur batterie"
        (( secteur == 1 )) && signaler $WARNING "fonctionnement sur batterie (${charge} %)"
    fi
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune batterie sur cette machine"; exit $UNKNOWN; }
mesure sante "$pire" "%" "${seuil_warning}:" "${seuil_critical}:"
mesure charge "$charge_min" "%"
conclure "${total} batterie(s), ${pire} % de la capacité d'usine, charge ${charge_min} %"
