#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mitigations_cpu.sh
# Description : Liste les failles matérielles du processeur (Spectre, MDS,
#               Downfall, Inception…) contre lesquelles le noyau n'est pas
#               protégé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_mitigations_cpu.sh [-E <valeur>] [-I] [-S] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « mitigations=off » ajouté pour gagner 10 % un jour de charge, un microcode
# jamais mis à jour : la machine redevient lisible par n'importe quel
# processus. Dans une machine virtuelle, tout dépend de ce que l'hyperviseur
# expose, et l'état peut rester inconnu.
#
# Contrôles :
#   - faille non corrigée (« Vulnerable ») → CRITICAL
#   - protections coupées au démarrage (mitigations=off) → CRITICAL
#   - état masqué par l'hyperviseur → WARNING, sauf avec -I
#   - avec -S, protection qui demanderait de couper l'hyperthreading → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Machine virtuelle :
#   ./check_mitigations_cpu.sh -I
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_mitigations_cpu]=/usr/lib/nagios/plugins/check_mitigations_cpu.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exclusion=""
inconnu_ok=0
hyperthreading=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des failles à ignorer
  -I  Ne pas signaler les états que l'hyperviseur masque
  -S  Signaler aussi les protections incomplètes à cause de l'hyperthreading
AIDE
}

while getopts "E:ISh" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        I) inconnu_ok=1 ;;
        S) hyperthreading=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }

prefixe="Failles processeur"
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

racine=/sys/devices/system/cpu/vulnerabilities
[[ -d "$racine" ]] || { echo "UNKNOWN - ${prefixe} : noyau trop ancien, états non publiés"; exit $UNKNOWN; }
total=0; vulnerables=0; protegees=0; inconnues=""; partielles=""
grep -qwE 'mitigations=off|nospectre_v2|spectre_v2=off|nopti|mds=off' "/proc/cmdline" && signaler $CRITICAL "protections coupées au démarrage ($(grep -owE 'mitigations=off|nospectre_v2|spectre_v2=off|nopti|mds=off' "/proc/cmdline" | paste -sd' '))"
for f in "${racine}"/*; do
    [[ -r "$f" ]] || continue
    nom=${f##*/}; [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); lu=$(cat "$f")
    case $lu in
        Vulnerable*|*"Processor vulnerable"*) vulnerables=$((vulnerables + 1)); signaler $CRITICAL "${nom} : non protégé (${lu:0:90})" ;;
        Unknown*) inconnues+="${inconnues:+, }${nom}" ;;
        Mitigation*) protegees=$((protegees + 1)); [[ "$lu" == *"SMT vulnerable"* ]] && partielles+="${partielles:+, }${nom}" ;;
    esac
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun état lisible"; exit $UNKNOWN; }
[[ -n "$inconnues" && "$inconnu_ok" == "0" ]] && signaler $WARNING "état masqué par l'hyperviseur : ${inconnues}"
[[ -n "$partielles" && "$hyperthreading" == "1" ]] && signaler $WARNING "protection incomplète avec l'hyperthreading : ${partielles}"
mesure failles_connues "$total"
mesure failles_non_protegees "$vulnerables" "" "" 1
mesure failles_protegees "$protegees"
conclure "${total} failles connues du noyau, ${protegees} contournées, $((total - protegees - vulnerables)) sans objet"
