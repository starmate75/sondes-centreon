#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_watchdog_materiel.sh
# Description : Vérifie que le chien de garde matériel est armé et nourri, et
#               si le dernier redémarrage lui est dû
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_watchdog_materiel.sh [-P <valeur>] [-w <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le chien de garde redémarre une machine figée que plus personne ne peut
# joindre. Encore faut-il que quelqu'un l'ait activé : le pilote seul ne fait
# rien tant que systemd (RuntimeWatchdogSec) ou un démon n'ouvre pas le
# périphérique.
#
# Contrôles :
#   - périphérique absent → CRITICAL ; présent mais jamais armé → CRITICAL
#   - dernier démarrage provoqué par le chien de garde → WARNING : la machine
#     s'était figée
#   - délai avant redémarrage > -w secondes (défaut 300) → WARNING
#   - pilote logiciel (softdog) → WARNING : il meurt avec le noyau
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud de grappe, délai court :
#   ./check_watchdog_materiel.sh -w 60
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_watchdog_materiel]=/usr/lib/nagios/plugins/check_watchdog_materiel.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

peripherique="watchdog0"
seuil_warning=300

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -P  Périphérique (défaut watchdog0)
  -w  Délai maximum avant redémarrage, en secondes (défaut 300)
AIDE
}

while getopts "P:w:h" opt; do
    case $opt in
        P) peripherique="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$seuil_warning" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour seuil_warning : ${seuil_warning}"; exit $UNKNOWN; }
command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - systemctl introuvable"; exit $UNKNOWN; }

prefixe="Chien de garde"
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

d="/sys/class/watchdog/${peripherique}"
if [[ ! -d "$d" ]]; then signaler $CRITICAL "aucun chien de garde (${peripherique}) : pilote non chargé ou matériel sans cette fonction"; conclure ""; fi
nom=$(cat "${d}/identity" 2>/dev/null); situation=$(cat "${d}/state" 2>/dev/null); limite=$(cat "${d}/timeout" 2>/dev/null); cause=$(cat "${d}/bootstatus" 2>/dev/null)
[[ -n "$situation" ]] || { echo "UNKNOWN - ${prefixe} : état illisible (noyau sans WATCHDOG_SYSFS)"; exit $UNKNOWN; }
[[ "$situation" == "active" ]] || signaler $CRITICAL "${nom} présent mais jamais armé (RuntimeWatchdogSec dans /etc/systemd/system.conf)"
[[ "$nom" =~ ^[Ss]oftware ]] && signaler $WARNING "chien de garde logiciel (softdog), sans effet si le noyau se fige"
# WDIOF_CARDRESET, 0x20 : la carte a elle-même provoqué le dernier démarrage
(( (${cause:-0} & 32) != 0 )) && signaler $WARNING "dernier démarrage forcé par le chien de garde : la machine s'était figée"
[[ "$situation" == "active" ]] && LC_ALL=C awk -v a="${limite:-0}" -v b="$seuil_warning" 'BEGIN { exit !(a > b) }' && signaler $WARNING "redémarrage après ${limite} s seulement"
gardien=$(systemctl show -p RuntimeWatchdogUSec --value 2>/dev/null); [[ "$gardien" == "0" || "$gardien" == "infinity" ]] && gardien=""
mesure delai "${limite:-0}" "s" "$seuil_warning"
mesure arme "$([[ "$situation" == "active" ]] && echo 1 || echo 0)"
conclure "${nom} armé, redémarrage au bout de ${limite} s sans réponse${gardien:+, nourri par systemd}"
