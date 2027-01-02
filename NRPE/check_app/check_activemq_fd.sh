#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_activemq_fd.sh
# Description : Descripteurs de fichiers ouverts par la JVM ActiveMQ, en % de
#               sa limite « Max open files ». Chaque connexion cliente en
#               consomme au moins un : une fuite finit en « Too many open
#               files » et le broker refuse alors tout nouveau client.
# Version     : 1.3
# Modif       : 1.3 : motifs de case entre guillemets
# Usage       : ./check_activemq_fd.sh [-m motif] [-w %] [-c %] [-W min:max] [-C min:max]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# -----------------------------------------------------------------------------
# En root : /proc/<pid>/fd n'est lisible que par le propriétaire de la JVM.
#
#   sudoers : nrpe ALL=(root) NOPASSWD: /usr/lib/nagios/plugins/check_activemq_fd.sh
#   nrpe.cfg : command[check_activemq_fd]=sudo /usr/lib/nagios/plugins/check_activemq_fd.sh
#   Centreon : $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_activemq_fd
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
SEUIL_CRITICAL_MAX=1000    # CRITICAL si > 1000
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

ls "/proc/${pid}/fd" >/dev/null 2>&1 || { echo "UNKNOWN - /proc/${pid}/fd illisible : exécuter la sonde en root (sudo)"; exit $UNKNOWN; }

nb_fd=$(ls "/proc/${pid}/fd" 2>/dev/null | wc -l)
limite_fd=$(awk '/^Max open files/ {print $4}' "/proc/${pid}/limits" 2>/dev/null)
[[ "$limite_fd" =~ ^[0-9]+$ ]] || limite_fd=$(awk '{print $3}' /proc/sys/fs/file-nr 2>/dev/null)

[[ "$nb_fd" =~ ^[0-9]+$ && "$limite_fd" =~ ^[0-9]+$ && "$limite_fd" -gt 0 ]] \
    || { echo "UNKNOWN - Lecture des descripteurs du PID ${pid} impossible"; exit $UNKNOWN; }

# Plage au format perfdata Nagios (« min:max », « min: », « max ») ; vide si
# les deux bornes sont désactivées.
plage_perfdata() {
    local min="$1" max="$2"
    if (( min >= 0 && max >= 0 )); then echo "${min}:${max}"
    elif (( min >= 0 )); then echo "${min}:"
    elif (( max >= 0 )); then echo "${max}"
    fi
}

pct=$(( nb_fd * 100 / limite_fd ))
sortie="ActiveMQ PID ${pid} : ${nb_fd} descripteurs ouverts sur ${limite_fd} (${pct}%) | 'descripteurs'=${nb_fd};$(plage_perfdata "$warn_min" "$warn_max");$(plage_perfdata "$crit_min" "$crit_max");0;${limite_fd}"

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
if ecart=$(hors_plage "$nb_fd" "$crit_min" "$crit_max"); then
    code=$CRITICAL; motifs+="${motifs:+ / }descripteurs ${ecart}"
elif ecart=$(hors_plage "$nb_fd" "$warn_min" "$warn_max"); then
    (( code < WARNING )) && code=$WARNING
    motifs+="${motifs:+ / }descripteurs ${ecart}"
fi

case $code in
    "$OK")       etat="OK" ;;
    "$WARNING")  etat="WARNING" ;;
    "$CRITICAL") etat="CRITICAL" ;;
esac
echo "${etat} - ${motifs:+${motifs} - }${sortie}"
exit $code
