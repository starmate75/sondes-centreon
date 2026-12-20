#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_memoire.sh
# Description : Vérifie le taux d'utilisation de la RAM et identifie les
#               processus les plus consommateurs en cas d'alerte
# Date        : 2026-08-06
# Version     : 3.0
# Usage       : ./check_memoire.sh [-w <warn>] [-c <crit>] [-p <top>] [-a]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Calcule l'occupation RAM depuis /proc/meminfo. Par défaut le calcul se base sur
# MemAvailable, qui reflète la mémoire réellement mobilisable par une nouvelle
# application (le cache est récupérable) : c'est l'indicateur pertinent pour
# décider s'il y a un problème. L'option -a bascule sur le calcul classique
# MemTotal-MemFree, plus pessimiste. En cas de dépassement de seuil, remonte le
# top N des processus par mémoire résidente.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut :
#   ./check_memoire.sh
#
#   Avec seuils personnalisés :
#   ./check_memoire.sh -w 75 -c 90
#
#   Top 10 processus et calcul sans tenir compte du cache récupérable :
#   ./check_memoire.sh -w 75 -c 90 -p 10 -a
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_memoire.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_memoire]=/usr/lib/nagios/plugins/check_memoire.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_memoire -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_memoire : /usr/lib/nagios/plugins/check_memoire.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_memoire!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

warning=80
critical=90
top_n=5
ignorer_cache=0

afficher_aide() {
    echo "Usage : $(basename "$0") [-w <warn>] [-c <crit>] [-p <top>] [-a]"
    echo ""
    echo "  -w  Seuil WARNING en % d'utilisation RAM                 (défaut: 80)"
    echo "  -c  Seuil CRITICAL en % d'utilisation RAM                (défaut: 90)"
    echo "  -p  Nombre de processus remontés en cas d'alerte         (défaut: 5)"
    echo "  -a  Calcul MemTotal-MemFree au lieu de MemAvailable"
    echo "  -h  Afficher cette aide"
    exit $OK
}

while getopts "w:c:p:ah" opt; do
    case $opt in
        w) warning="$OPTARG" ;;
        c) critical="$OPTARG" ;;
        p) top_n="$OPTARG" ;;
        a) ignorer_cache=1 ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

for valeur in "$warning" "$critical" "$top_n"; do
    if ! [[ "$valeur" =~ ^[0-9]+$ ]]; then
        echo "UNKNOWN - Valeur non numérique : $valeur"
        exit $UNKNOWN
    fi
done

if [[ ! -r /proc/meminfo ]]; then
    echo "UNKNOWN - Impossible de lire /proc/meminfo"
    exit $UNKNOWN
fi

total_kb=$(awk '/^MemTotal:/     {print $2}' /proc/meminfo)
libre_kb=$(awk '/^MemFree:/      {print $2}' /proc/meminfo)
dispo_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
cache_kb=$(awk '/^Cached:/       {print $2; exit}' /proc/meminfo)
tampon_kb=$(awk '/^Buffers:/     {print $2}' /proc/meminfo)

if [[ -z "$total_kb" || "$total_kb" -eq 0 ]]; then
    echo "UNKNOWN - Impossible de lire les informations mémoire"
    exit $UNKNOWN
fi

# MemAvailable absent sur les très vieux noyaux : repli sur libre+cache+tampons
if [[ -z "$dispo_kb" ]]; then
    dispo_kb=$(( libre_kb + cache_kb + tampon_kb ))
fi

if [[ "$ignorer_cache" -eq 1 ]]; then
    utilise_kb=$(( total_kb - libre_kb ))
else
    utilise_kb=$(( total_kb - dispo_kb ))
fi

pourcentage=$(( utilise_kb * 100 / total_kb ))
utilise_mo=$(( utilise_kb / 1024 ))
total_mo=$(( total_kb / 1024 ))
dispo_mo=$(( dispo_kb / 1024 ))

if [[ "$pourcentage" -ge "$critical" ]]; then
    statut="CRITICAL"
    code_retour=$CRITICAL
elif [[ "$pourcentage" -ge "$warning" ]]; then
    statut="WARNING"
    code_retour=$WARNING
else
    statut="OK"
    code_retour=$OK
fi

# Top N processus par mémoire résidente, agrégée par nom de processus : un
# navigateur ou un serveur applicatif éclaté en dizaines de PID pèse en réalité
# la somme de ses enfants, invisible si on regarde les PID isolément.
top_processus_memoire() {
    ps -eo rss=,comm= 2>/dev/null | awk -v total="$total_kb" '
        { rss[substr($0, index($0, $2))] += $1 }
        END {
            for (nom in rss) printf "%d %.1f %s\n", rss[nom] / 1024, rss[nom] * 100 / total, nom
        }' | sort -rn | head -n "$top_n"
}

resume_top=""
detail_long=""

if [[ "$code_retour" -ne "$OK" ]]; then
    top_brut=$(top_processus_memoire)
    if [[ -n "$top_brut" ]]; then
        resume_top=$(echo "$top_brut" | head -3 | awk '{ nom = $3; for (i = 4; i <= NF; i++) nom = nom " " $i; printf "%s%s=%sMo(%s%%)", (NR > 1 ? ", " : ""), nom, $1, $2 }')
        detail_long="Top ${top_n} processus par mémoire résidente :"$'\n'"$(echo "$top_brut" | awk '{ nom = $3; for (i = 4; i <= NF; i++) nom = nom " " $i; printf "  %8s Mo  %5s%%  %s\n", $1, $2, nom }')"
    fi
fi

message="RAM utilisée: ${pourcentage}% (${utilise_mo}/${total_mo} Mo, ${dispo_mo} Mo disponibles)"
[[ -n "$resume_top" ]] && message="${message}. Top RAM: ${resume_top}"

perfdata="'ram'=${pourcentage}%;${warning};${critical};0;100 'ram_utilisee'=${utilise_mo}MB;;;0;${total_mo} 'ram_disponible'=${dispo_mo}MB;;;0;${total_mo}"

echo "${statut} - ${message} | ${perfdata}"
[[ -n "$detail_long" ]] && echo "${detail_long}"

exit $code_retour
