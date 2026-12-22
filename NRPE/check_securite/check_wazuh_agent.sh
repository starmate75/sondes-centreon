#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wazuh_agent.sh
# Description : Vérifie que l'agent Wazuh d'une machine est réellement connecté
#               à son serveur, et que ses modules tournent
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_wazuh_agent.sh [-R <valeur>] [-w <n>] [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'agent écrit lui-même son état dans un fichier : c'est la source la plus
# sûre côté machine. « Service actif » ne suffit pas, puisqu'un agent refusé
# par le serveur (clé en double, version trop récente) reste en marche et
# réessaie sans fin.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - agent non connecté → CRITICAL
#   - dernier accusé de réception du serveur ≥ -w / -c secondes (défaut 300 /
#     1800)
#   - processus de l'agent arrêté → CRITICAL
#   - file d'événements saturée → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Agent installé ailleurs :
#   ./check_wazuh_agent.sh -R /opt/ossec
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_wazuh_agent]=/usr/bin/sudo /usr/lib/nagios/plugins/check_wazuh_agent.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

racine="/var/ossec"
seuil_warning=300
seuil_critical=1800

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -R  Répertoire de l'agent (défaut /var/ossec)
  -w  Dernier accusé de réception avant WARNING, en secondes (défaut 300)
  -c  Dernier accusé de réception avant CRITICAL, en secondes (défaut 1800)
AIDE
}

while getopts "R:w:c:h" opt; do
    case $opt in
        R) racine="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Agent Wazuh"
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
fichier="${racine}/var/run/wazuh-agentd.state"
[[ -d "$racine" ]] || { echo "UNKNOWN - ${prefixe} : agent absent (${racine})"; exit $UNKNOWN; }
[[ -r "$fichier" ]] || { signaler $CRITICAL "agent arrêté (fichier d'état absent)"; conclure ""; }
lire() { sed -nE "s/^$1='([^']*)'.*/\1/p" "$fichier"; }
situation=$(lire status); accuse=$(lire last_ack); attente=$(lire msg_count); tampon=$(lire msg_buffer)
for p in wazuh-agentd wazuh-execd wazuh-syscheckd wazuh-logcollector wazuh-modulesd; do pgrep -x "${p:0:15}" >/dev/null || signaler $CRITICAL "${p} arrêté"; done
case $situation in
    connected) ;;
    pending) signaler $CRITICAL "en attente de réponse du serveur (pending)" ;;
    *) signaler $CRITICAL "déconnecté du serveur (${situation:-état inconnu}) : $(grep -E 'ERROR|WARNING' "${racine}/logs/ossec.log" 2>/dev/null | tail -n 1 | cut -c21-160)" ;;
esac
silence=0
if [[ -n "$accuse" ]]; then silence=$(( $(date +%s) - $(date -d "$accuse" +%s) )); comparer "$silence" "$seuil_warning" "$seuil_critical" "dernier accusé de réception il y a $(duree "$silence")"
else signaler $CRITICAL "aucun accusé de réception du serveur"; fi
capacite=$(sed -nE 's/.*<queue_size>([0-9]+)<.*/\1/p' "${racine}/etc/ossec.conf" 2>/dev/null | head -n 1); capacite=${capacite:-5000}
(( ${tampon:-0} * 100 / capacite >= 90 )) && signaler $WARNING "file d'événements presque pleine (${tampon} sur ${capacite}), alertes bientôt perdues"
serveur=$(sed -nE 's/.*<address>([^<]+)<.*/\1/p' "${racine}/etc/ossec.conf" 2>/dev/null | head -n 1)
mesure age_accuse "$silence" "s" "$seuil_warning" "$seuil_critical"
mesure evenements "${attente:-0}" "c"
mesure file_attente "${tampon:-0}"
conclure "connecté${serveur:+ à ${serveur}}, dernier accusé de réception il y a ${silence} s"
