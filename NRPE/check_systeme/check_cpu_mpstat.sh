#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cpu_mpstat.sh
# Description : Vérifie l'utilisation CPU (user/system/iowait) et identifie les
#               processus responsables en cas d'alerte
# Date        : 2026-08-06
# Version     : 2.0
# Usage       : ./check_cpu_mpstat.sh [-w <warn>] [-c <crit>] [-i <intervalle>] [-n <rapports>] [-p <top>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Mesure les pourcentages CPU via mpstat, avec repli sur /proc/stat si sysstat
# n'est pas installé. En cas de dépassement de seuil, mesure la consommation CPU
# réelle de chaque processus sur une fenêtre glissante et remonte le top N, ainsi
# que les processus bloqués en attente d'E/S (état D) — ces derniers n'apparaissent
# pas dans le CPU utilisateur mais expliquent les pics d'iowait.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification CPU avec seuils globaux :
#   ./check_cpu_mpstat.sh -w 70 -c 90
#
#   Avec seuils spécifiques par type :
#   ./check_cpu_mpstat.sh -uw 60 -uc 85 -iw 30 -ic 60 -sw 50 -sc 80
#
#   Top 10 processus au lieu du top 5 :
#   ./check_cpu_mpstat.sh -w 70 -c 90 -p 10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cpu_mpstat.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_cpu_mpstat]=/usr/lib/nagios/plugins/check_cpu_mpstat.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_cpu_mpstat -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_cpu_mpstat : /usr/lib/nagios/plugins/check_cpu_mpstat.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_cpu_mpstat!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

MPSTAT=$(command -v mpstat)

seuil_warning=70
seuil_critical=90
intervalle=1
nb_rapports=3
top_n=5
fenetre_mesure=1

user_w=$seuil_warning
sys_w=$seuil_warning
io_w=$seuil_warning
user_c=$seuil_critical
sys_c=$seuil_critical
io_c=$seuil_critical

afficher_aide() {
    echo "Usage : $(basename "$0") [-w <warn>] [-c <crit>] [-i <intervalle>] [-n <rapports>] [-p <top>]"
    echo ""
    echo "  -w  <n> : seuil WARNING global en % (user/system/iowait)  (défaut: 70)"
    echo "  -c  <n> : seuil CRITICAL global en %                      (défaut: 90)"
    echo "  -uw <n> : seuil WARNING pour le CPU user"
    echo "  -uc <n> : seuil CRITICAL pour le CPU user"
    echo "  -sw <n> : seuil WARNING pour le CPU system"
    echo "  -sc <n> : seuil CRITICAL pour le CPU system"
    echo "  -iw <n> : seuil WARNING pour l'iowait"
    echo "  -ic <n> : seuil CRITICAL pour l'iowait"
    echo "  -i  <n> : intervalle mpstat en secondes                   (défaut: 1)"
    echo "  -n  <n> : nombre de rapports mpstat                       (défaut: 3)"
    echo "  -p  <n> : nombre de processus remontés en cas d'alerte    (défaut: 5)"
    echo "  -h      : affiche cette aide"
    exit $UNKNOWN
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)     afficher_aide ;;
        -w|--warning)  shift; seuil_warning=$1; user_w=$1; sys_w=$1; io_w=$1 ;;
        -c|--critical) shift; seuil_critical=$1; user_c=$1; sys_c=$1; io_c=$1 ;;
        -uw)           shift; user_w=$1 ;;
        -uc)           shift; user_c=$1 ;;
        -sw)           shift; sys_w=$1 ;;
        -sc)           shift; sys_c=$1 ;;
        -iw)           shift; io_w=$1 ;;
        -ic)           shift; io_c=$1 ;;
        -i|--interval) shift; intervalle=$1 ;;
        -n|--number)   shift; nb_rapports=$1 ;;
        -p|--top)      shift; top_n=$1 ;;
        *)             echo "UNKNOWN - Argument inconnu : $1"; exit $UNKNOWN ;;
    esac
    shift
done

for valeur in "$user_w" "$user_c" "$sys_w" "$sys_c" "$io_w" "$io_c" "$top_n"; do
    if ! [[ "$valeur" =~ ^[0-9]+$ ]]; then
        echo "UNKNOWN - Seuil non numérique : $valeur"
        exit $UNKNOWN
    fi
done

# Instantané des compteurs CPU par processus : pid, nom, état, ticks cumulés
# Le nom du processus peut contenir des espaces et des parenthèses : la capture
# gloutonne sur /\(.*\)/ coupe bien à la dernière parenthèse fermante.
instantane_processus() {
    awk '{
        if (match($0, /\(.*\)/)) {
            nom = substr($0, RSTART + 1, RLENGTH - 2)
            reste = substr($0, RSTART + RLENGTH + 1)
            split(reste, champ, " ")
            print $1, champ[1], champ[12] + champ[13], nom
        }
    }' /proc/[0-9]*/stat 2>/dev/null
}

# Consommation CPU réelle par processus mesurée entre deux instantanés
top_processus_cpu() {
    local passe1 passe2 ticks_par_sec
    ticks_par_sec=$(getconf CLK_TCK 2>/dev/null)
    [[ -z "$ticks_par_sec" || "$ticks_par_sec" -le 0 ]] && ticks_par_sec=100

    passe1=$(instantane_processus)
    [[ -z "$passe1" ]] && return
    sleep "$fenetre_mesure"
    passe2=$(instantane_processus)
    [[ -z "$passe2" ]] && return

    awk -v tick="$ticks_par_sec" -v duree="$fenetre_mesure" -v nb="$top_n" '
        NR == FNR { avant[$1] = $3; next }
        {
            if ($1 in avant) {
                delta = $3 - avant[$1]
                if (delta > 0) {
                    nom = $4
                    for (i = 5; i <= NF; i++) nom = nom " " $i
                    cumul[nom] += delta
                }
            }
        }
        END {
            for (nom in cumul) printf "%.1f %s\n", cumul[nom] * 100 / (tick * duree), nom
        }
    ' <(echo "$passe1") <(echo "$passe2") | sort -rn | head -n "$top_n"
}

# Processus bloqués en attente d'E/S ininterruptible (état D)
# La sonde s'observe elle-même pendant qu'elle parcourt /proc : on l'exclut.
processus_attente_es() {
    instantane_processus | awk -v moi="$$" '$1 != moi && $2 == "D" { nom = $4; for (i = 5; i <= NF; i++) nom = nom " " $i; print nom }' | sort | uniq -c | sort -rn
}

# Mesure des pourcentages CPU globaux via /proc/stat (repli si mpstat absent)
cpu_via_proc_stat() {
    local avant apres
    read -r _ a1 a2 a3 a4 a5 a6 a7 _ < /proc/stat || return 1
    avant="$a1 $a2 $a3 $a4 $a5 $a6 $a7"
    sleep "$intervalle"
    read -r _ b1 b2 b3 b4 b5 b6 b7 _ < /proc/stat || return 1
    apres="$b1 $b2 $b3 $b4 $b5 $b6 $b7"

    awk -v avant="$avant" -v apres="$apres" '
        BEGIN {
            split(avant, a, " "); split(apres, b, " ")
            total = 0
            for (i = 1; i <= 7; i++) { d[i] = b[i] - a[i]; total += d[i] }
            if (total <= 0) exit 1
            printf "%d %d %d %d\n", (d[1]+d[2])*100/total, d[3]*100/total, d[5]*100/total, d[4]*100/total
        }'
}

if [[ -n "$MPSTAT" && -x "$MPSTAT" ]]; then
    rapport=$("$MPSTAT" "$intervalle" "$nb_rapports" 2>/dev/null | awk '/^(Average|Moyenne):/ && $2 == "all" {print $3, $5, $6, $NF}')
    if [[ -n "$rapport" ]]; then
        read -r cpu_user cpu_sys cpu_iowait cpu_idle <<< "$rapport"
        cpu_user="${cpu_user%.*}"
        cpu_sys="${cpu_sys%.*}"
        cpu_iowait="${cpu_iowait%.*}"
        cpu_idle="${cpu_idle%.*}"
    fi
fi

if [[ -z "${cpu_user:-}" ]]; then
    rapport=$(cpu_via_proc_stat) || {
        echo "UNKNOWN - Impossible de mesurer l'utilisation CPU (ni mpstat ni /proc/stat exploitables)"
        exit $UNKNOWN
    }
    read -r cpu_user cpu_sys cpu_iowait cpu_idle <<< "$rapport"
fi

cpu_user="${cpu_user:-0}"
cpu_sys="${cpu_sys:-0}"
cpu_iowait="${cpu_iowait:-0}"
cpu_idle="${cpu_idle:-0}"

if (( cpu_user >= user_c || cpu_sys >= sys_c || cpu_iowait >= io_c )); then
    statut="CRITICAL"
    code_retour=$CRITICAL
elif (( cpu_user >= user_w || cpu_sys >= sys_w || cpu_iowait >= io_w )); then
    statut="WARNING"
    code_retour=$WARNING
else
    statut="OK"
    code_retour=$OK
fi

nb_attente_es=0
resume_top=""
detail_long=""

if [[ "$code_retour" -ne "$OK" ]]; then
    top_brut=$(top_processus_cpu)
    attente_brut=$(processus_attente_es)
    nb_attente_es=$(echo "$attente_brut" | awk '{ total += $1 } END { print total + 0 }')

    if [[ -n "$top_brut" ]]; then
        resume_top=$(echo "$top_brut" | head -3 | awk '{ nom = $2; for (i = 3; i <= NF; i++) nom = nom " " $i; printf "%s%s=%s%%", (NR > 1 ? ", " : ""), nom, $1 }')
        detail_long=$(echo "$top_brut" | awk '{ nom = $2; for (i = 3; i <= NF; i++) nom = nom " " $i; printf "  %6s%%  %s\n", $1, nom }')
        detail_long="Top ${top_n} processus CPU (mesuré sur ${fenetre_mesure}s) :"$'\n'"${detail_long}"
    fi

    if [[ "$nb_attente_es" -gt 0 ]]; then
        liste_es=$(echo "$attente_brut" | head -3 | awk '{ nom = $2; for (i = 3; i <= NF; i++) nom = nom " " $i; printf "%s%s(x%s)", (NR > 1 ? ", " : ""), nom, $1 }')
        [[ -n "$detail_long" ]] && detail_long="${detail_long}"$'\n'
        detail_long="${detail_long}Processus en attente d'E/S (état D) :"$'\n'"$(echo "$attente_brut" | awk '{ nom = $2; for (i = 3; i <= NF; i++) nom = nom " " $i; printf "  x%-4s %s\n", $1, nom }')"
    fi
fi

message="CPU ${statut} : user=${cpu_user}% system=${cpu_sys}% iowait=${cpu_iowait}% idle=${cpu_idle}%"
[[ -n "$resume_top" ]] && message="${message}. Top CPU: ${resume_top}"
if [[ "$nb_attente_es" -gt 0 ]]; then
    message="${message}. ${nb_attente_es} proc en attente E/S: ${liste_es}"
fi

perfdata="'cpu_user'=${cpu_user}%;${user_w};${user_c};0;100 'cpu_sys'=${cpu_sys}%;${sys_w};${sys_c};0;100 'cpu_iowait'=${cpu_iowait}%;${io_w};${io_c};0;100 'cpu_idle'=${cpu_idle}%;;;0;100 'procs_attente_es'=${nb_attente_es};;;0"

echo "${message} | ${perfdata}"
[[ -n "$detail_long" ]] && echo "${detail_long}"

exit $code_retour
