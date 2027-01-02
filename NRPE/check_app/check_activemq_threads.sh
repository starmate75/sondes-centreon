#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_activemq_threads.sh
# Description : Threads de la JVM ActiveMQ, en % de deux plafonds : la plus
#               basse entre « Max processes » (RLIMIT_NPROC) et
#               kernel.threads-max d'une part, et le TasksMax du service
#               systemd d'autre part (pids.max du cgroup, comparé à
#               pids.current : toutes les tâches du cgroup, pas seulement la
#               JVM). Le plus chargé des deux fixe l'état. Au plafond, le
#               broker échoue en « unable to create new native thread ».
# Version     : 1.4
# Modif       : 1.4 : motifs de case entre guillemets
# Usage       : ./check_activemq_threads.sh [-m motif] [-w %] [-c %] [-W min:max] [-C min:max]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# -----------------------------------------------------------------------------
# Pas besoin de root : /proc/<pid>/status, /proc/<pid>/limits et pids.max du
# cgroup sont lisibles par tous.
#
#   nrpe.cfg : command[check_activemq_threads]=/usr/lib/nagios/plugins/check_activemq_threads.sh
#   Centreon : $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_activemq_threads
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

export LC_ALL=C

# --- Réglages par défaut (modifiables ici ou par les options) ---
MOTIF='activemq\.jar'      # motif pgrep -f de la JVM
PROCESSUS='java'           # nom du processus de la JVM (/proc/<pid>/comm)
SEUIL_WARNING=80           # % de la limite, WARNING au-dessus
SEUIL_CRITICAL=90          # % de la limite, CRITICAL au-dessus
# Plage normale en nombre absolu : hors plage = alerte. -1 désactive une borne.
SEUIL_CRITICAL_MIN=100     # CRITICAL si < 100
SEUIL_CRITICAL_MAX=10000   # CRITICAL si > 10000
SEUIL_WARNING_MIN=-1
SEUIL_WARNING_MAX=-1

motif="$MOTIF"
seuil_warning=$SEUIL_WARNING
seuil_critical=$SEUIL_CRITICAL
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

while getopts "m:w:c:W:C:h" opt; do
    case $opt in
        m) motif="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        W) lire_plage "$OPTARG" warn_min warn_max || exit $UNKNOWN ;;
        C) lire_plage "$OPTARG" crit_min crit_max || exit $UNKNOWN ;;
        h) echo "Usage: $(basename "$0") [-m motif] [-w %] [-c %] [-W min:max] [-C min:max]  (-1 = désactivé ; défaut : ${MOTIF} / ${SEUIL_WARNING}% / ${SEUIL_CRITICAL}% / C ${SEUIL_CRITICAL_MIN}:${SEUIL_CRITICAL_MAX} / W ${SEUIL_WARNING_MIN}:${SEUIL_WARNING_MAX})"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critical" =~ ^[0-9]+$ ]] \
    || { echo "UNKNOWN - Seuils non entiers : ${seuil_warning} / ${seuil_critical}"; exit $UNKNOWN; }
for valeur in "$crit_min" "$crit_max" "$warn_min" "$warn_max"; do
    [[ "$valeur" =~ ^(-1|[0-9]+)$ ]] || { echo "UNKNOWN - Borne invalide : ${valeur}"; exit $UNKNOWN; }
done

# Le motif apparaît aussi dans le script de lancement (bin/activemq) et dans
# toute commande qui le cite (watch, grep…) : seul un processus java compte,
# sinon une JVM arrêtée passerait pour vivante.
pid=""
for candidat in $(pgrep -f -- "$motif" 2>/dev/null); do
    if [[ "$(cat "/proc/${candidat}/comm" 2>/dev/null)" == "$PROCESSUS" ]]; then
        pid="$candidat"
        break
    fi
done
[[ -z "$pid" ]] && { echo "CRITICAL - JVM ActiveMQ arrêtée (motif « ${motif} »)"; exit $CRITICAL; }

nb_threads=$(awk '/^Threads:/ {print $2}' "/proc/${pid}/status" 2>/dev/null)
limite_threads=$(cat /proc/sys/kernel/threads-max 2>/dev/null)
limite_nproc=$(awk '/^Max processes/ {print $3}' "/proc/${pid}/limits" 2>/dev/null)
[[ "$limite_nproc" =~ ^[0-9]+$ ]] && (( limite_nproc < limite_threads )) && limite_threads=$limite_nproc

# TasksMax de systemd n'apparaît pas dans /proc/<pid>/limits : il se lit dans
# pids.max du cgroup (« 0::<chemin> » en v2, « N:pids:<chemin> » en v1).
chemin_cgroup=$(awk -F: '$1 == "0" && $2 == "" {print $3}' "/proc/${pid}/cgroup" 2>/dev/null)
fichier_pids="/sys/fs/cgroup${chemin_cgroup}/pids.max"
if [[ -z "$chemin_cgroup" || ! -r "$fichier_pids" ]]; then
    chemin_cgroup=$(awk -F: '$2 ~ /(^|,)pids(,|$)/ {print $3}' "/proc/${pid}/cgroup" 2>/dev/null)
    fichier_pids="/sys/fs/cgroup/pids${chemin_cgroup}/pids.max"
fi
limite_cgroup=$(cat "$fichier_pids" 2>/dev/null)
taches_cgroup=$(cat "${fichier_pids%/pids.max}/pids.current" 2>/dev/null)

[[ "$nb_threads" =~ ^[0-9]+$ && "$limite_threads" =~ ^[0-9]+$ && "$limite_threads" -gt 0 ]] \
    || { echo "UNKNOWN - Lecture des threads du PID ${pid} impossible"; exit $UNKNOWN; }

# Plage au format perfdata Nagios (« min:max », « min: », « max ») ; vide si
# les deux bornes sont désactivées.
plage_perfdata() {
    local min="$1" max="$2"
    if (( min >= 0 && max >= 0 )); then echo "${min}:${max}"
    elif (( min >= 0 )); then echo "${min}:"
    elif (( max >= 0 )); then echo "${max}"
    fi
}

pct=$(( nb_threads * 100 / limite_threads ))
sortie="ActiveMQ PID ${pid} : ${nb_threads} threads sur ${limite_threads} (${pct}%)"
perfdata="'threads'=${nb_threads};$(plage_perfdata "$warn_min" "$warn_max");$(plage_perfdata "$crit_min" "$crit_max");0;${limite_threads}"

# pids.max vaut « max » sans TasksMax : seul le plafond précédent s'applique.
if [[ "$limite_cgroup" =~ ^[0-9]+$ && "$limite_cgroup" -gt 0 && "$taches_cgroup" =~ ^[0-9]+$ ]]; then
    pct_cgroup=$(( taches_cgroup * 100 / limite_cgroup ))
    (( pct_cgroup > pct )) && pct=$pct_cgroup
    sortie+=" / cgroup ${taches_cgroup} tâches sur ${limite_cgroup} (${pct_cgroup}%)"
    perfdata+=" 'taches_cgroup'=${taches_cgroup};$(( limite_cgroup * seuil_warning / 100 ));$(( limite_cgroup * seuil_critical / 100 ));0;${limite_cgroup}"
fi
sortie+=" | ${perfdata}"

# Deux lectures : saturation (en % de la limite) et plage normale (en nombre
# absolu). La plus grave fixe l'état.
code=$OK
motifs=""
if (( pct >= seuil_critical )); then
    code=$CRITICAL; motifs+="${motifs:+ / }saturation"
elif (( pct >= seuil_warning )); then
    code=$WARNING; motifs+="${motifs:+ / }saturation"
fi
# Plage normale : hors bornes = alerte (borne à -1 ignorée).
hors_plage() {
    local valeur="$1" min="$2" max="$3"
    (( min >= 0 && valeur < min )) && { echo "< ${min}"; return 0; }
    (( max >= 0 && valeur > max )) && { echo "> ${max}"; return 0; }
    return 1
}
if ecart=$(hors_plage "$nb_threads" "$crit_min" "$crit_max"); then
    code=$CRITICAL; motifs+="${motifs:+ / }threads ${ecart}"
elif ecart=$(hors_plage "$nb_threads" "$warn_min" "$warn_max"); then
    (( code < WARNING )) && code=$WARNING
    motifs+="${motifs:+ / }threads ${ecart}"
fi

case $code in
    "$OK")       etat="OK" ;;
    "$WARNING")  etat="WARNING" ;;
    "$CRITICAL") etat="CRITICAL" ;;
esac
echo "${etat} - ${motifs:+${motifs} - }${sortie}"
exit $code
