#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_activemq_61614.sh
# Description : Détection de panne ActiveMQ sur le port 61614 (WebSocket) :
#               JVM présente, port en écoute, et nombre de connexions établies
#               dans une plage normale. Hors plage = alerte.
# Date        : 2026-12-10
# Version     : 1.2
# Usage       : ./check_activemq_61614.sh [-W min:max] [-C min:max]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# -----------------------------------------------------------------------------
# Pas besoin de root : ss sans -p et pgrep lisent tout en utilisateur nrpe.
#
#   nrpe.cfg : command[check_activemq_61614]=/usr/lib/nagios/plugins/check_activemq_61614.sh
#   Centreon : $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_activemq_61614
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

export LC_ALL=C

# --- Réglages par défaut (modifiables ici ou par les options) ---
PORT=61614
PROTOCOLE="WebSocket"
MOTIF='activemq\.jar'      # motif pgrep -f de la JVM
# Plage normale de connexions établies : hors plage = alerte. -1 désactive une borne.
SEUIL_CRITICAL_MIN=1
SEUIL_CRITICAL_MAX=-1
SEUIL_WARNING_MIN=101
SEUIL_WARNING_MAX=-1

crit_min=$SEUIL_CRITICAL_MIN
crit_max=$SEUIL_CRITICAL_MAX
warn_min=$SEUIL_WARNING_MIN
warn_max=$SEUIL_WARNING_MAX

# Lit une plage « min:max » (une borne vide ou -1 = désactivée) ou « -1 »
# seul (plage désactivée) dans les deux variables nommées.
lire_plage() {
    local plage="$1" min max
    if [[ "$plage" == "-1" ]]; then
        min=-1; max=-1
    elif [[ "$plage" =~ ^(-1|[0-9]*):(-1|[0-9]*)$ ]]; then
        min="${BASH_REMATCH[1]:--1}"; max="${BASH_REMATCH[2]:--1}"
    else
        echo "UNKNOWN - Plage invalide : ${plage} (attendu min:max ou -1)"; return 1
    fi
    printf -v "$2" '%s' "$min"; printf -v "$3" '%s' "$max"
}

while getopts "W:C:h" opt; do
    case $opt in
        W) lire_plage "$OPTARG" warn_min warn_max || exit $UNKNOWN ;;
        C) lire_plage "$OPTARG" crit_min crit_max || exit $UNKNOWN ;;
        h) echo "Usage: $(basename "$0") [-W min:max] [-C min:max]  (-1 = désactivé ; défaut : C ${SEUIL_CRITICAL_MIN}:${SEUIL_CRITICAL_MAX} / W ${SEUIL_WARNING_MIN}:${SEUIL_WARNING_MAX})"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

for valeur in "$crit_min" "$crit_max" "$warn_min" "$warn_max"; do
    [[ "$valeur" =~ ^(-1|[0-9]+)$ ]] || { echo "UNKNOWN - Borne invalide : ${valeur}"; exit $UNKNOWN; }
done
command -v ss >/dev/null 2>&1 || { echo "UNKNOWN - ss introuvable (iproute2)"; exit $UNKNOWN; }

# Plage au format perfdata Nagios (« min:max », « min: », « max ») ; vide si
# les deux bornes sont désactivées.
plage_perfdata() {
    local min="$1" max="$2"
    if (( min >= 0 && max >= 0 )); then echo "${min}:${max}"
    elif (( min >= 0 )); then echo "${min}:"
    elif (( max >= 0 )); then echo "${max}"
    fi
}

# Hors bornes = alerte (borne à -1 ignorée) ; affiche la borne franchie.
hors_plage() {
    local valeur="$1" min="$2" max="$3"
    (( min >= 0 && valeur < min )) && { echo "< ${min}"; return 0; }
    (( max >= 0 && valeur > max )) && { echo "> ${max}"; return 0; }
    return 1
}

libelle="ActiveMQ ${PROTOCOLE} (${PORT})"
perf_seuils="$(plage_perfdata "$warn_min" "$warn_max");$(plage_perfdata "$crit_min" "$crit_max");0"

# Seul un processus java compte : le motif apparaît aussi dans le script de
# lancement et dans toute commande qui le cite (watch, grep…).
jvm=""
for candidat in $(pgrep -f -- "$MOTIF" 2>/dev/null); do
    [[ "$(cat "/proc/${candidat}/comm" 2>/dev/null)" == "java" ]] && { jvm="$candidat"; break; }
done
[[ -n "$jvm" ]] \
    || { echo "CRITICAL - ${libelle} : JVM ActiveMQ arrêtée (motif « ${MOTIF} ») | 'connexions'=0;${perf_seuils}"; exit $CRITICAL; }

[[ -n "$(ss -Htln "( sport = :${PORT} )" 2>/dev/null)" ]] \
    || { echo "CRITICAL - ${libelle} : port ${PORT} non en écoute | 'connexions'=0;${perf_seuils}"; exit $CRITICAL; }

# Côté serveur uniquement (sport) : ni la socket LISTEN, ni TIME_WAIT, ni les
# connexions sortantes de la JVM.
nb_conn=$(ss -Htn state established "( sport = :${PORT} )" 2>/dev/null | wc -l)

sortie="${libelle} : ${nb_conn} connexions établies | 'connexions'=${nb_conn};${perf_seuils}"
if ecart=$(hors_plage "$nb_conn" "$crit_min" "$crit_max"); then
    echo "CRITICAL - connexions ${ecart} - ${sortie}"; exit $CRITICAL
elif ecart=$(hors_plage "$nb_conn" "$warn_min" "$warn_max"); then
    echo "WARNING - connexions ${ecart} - ${sortie}"; exit $WARNING
fi
echo "OK - ${sortie}"
exit $OK
