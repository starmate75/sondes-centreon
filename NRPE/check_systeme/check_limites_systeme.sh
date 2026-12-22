#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_limites_systeme.sh
# Description : Surveille les limites que le noyau impose et que rien ne signale
#               avant la panne : descripteurs de fichiers, processus, table de
#               suivi de connexions et ports éphémères disponibles
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_limites_systeme.sh [-m <descripteurs|processus|conntrack|ports>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="descripteurs"
seuil_warning=80
seuil_critical=90
libelle=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Limite surveillée :
        descripteurs descripteurs de fichiers ouverts (défaut)
        processus    processus et fils par rapport à pid_max
        conntrack    table de suivi de connexions du pare-feu
        ports        ports éphémères occupés
  -w  Seuil warning en pourcentage (défaut 80)
  -c  Seuil critical en pourcentage (défaut 90)
  -l  Libellé affiché dans la sortie

Ces limites provoquent des pannes brutales et peu lisibles une fois atteintes :
« too many open files », impossibilité de forker, paquets rejetés en silence.
AIDE
}

while getopts "m:w:c:l:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

case "$mode" in
    descripteurs)
        [[ -z "$libelle" ]] && libelle="Descripteurs de fichiers"
        [[ ! -r /proc/sys/fs/file-nr ]] && { echo "UNKNOWN - /proc/sys/fs/file-nr illisible"; exit $UNKNOWN; }
        # file-nr : alloués, libres parmi les alloués, maximum
        read -r alloues libres maximum < /proc/sys/fs/file-nr
        utilises=$(( alloues - libres ))
        [[ "${maximum:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : maximum illisible"; exit $UNKNOWN; }
        valeur="$utilises"
        limite="$maximum"
        unite=""
        ;;

    processus)
        [[ -z "$libelle" ]] && libelle="Processus"
        limite=$(cat /proc/sys/kernel/pid_max 2>/dev/null)
        [[ -z "$limite" ]] && { echo "UNKNOWN - pid_max illisible"; exit $UNKNOWN; }
        # Compter les fils et non les seuls processus : c'est eux qui consomment des PID
        valeur=$(ls -1d /proc/[0-9]*/task/[0-9]* 2>/dev/null | wc -l)
        [[ "${valeur:-0}" -eq 0 ]] && valeur=$(ls -1d /proc/[0-9]* 2>/dev/null | wc -l)
        unite=""
        ;;

    conntrack)
        [[ -z "$libelle" ]] && libelle="Suivi de connexions"
        if [[ -r /proc/sys/net/netfilter/nf_conntrack_count ]]; then
            valeur=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
            limite=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
        else
            # Sans module chargé, le suivi de connexions n'est simplement pas actif
            echo "UNKNOWN - ${libelle} : nf_conntrack non chargé sur cette machine"
            exit $UNKNOWN
        fi
        [[ -z "$limite" || "$limite" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : limite illisible"; exit $UNKNOWN; }
        unite=""
        ;;

    ports)
        [[ -z "$libelle" ]] && libelle="Ports éphémères"
        command -v ss >/dev/null 2>&1 || { echo "UNKNOWN - commande ss introuvable"; exit $UNKNOWN; }
        plage=$(cat /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null)
        [[ -z "$plage" ]] && { echo "UNKNOWN - ${libelle} : plage de ports illisible"; exit $UNKNOWN; }
        read -r debut fin <<< "$plage"
        limite=$(( fin - debut + 1 ))
        # Les sockets en TIME_WAIT occupent toujours leur port
        valeur=$(timeout 20 ss -tan 2>/dev/null | awk -v d="$debut" -v f="$fin" '
            NR > 1 {
                n = split($4, adresse, ":")
                port = adresse[n]
                if (port ~ /^[0-9]+$/ && port >= d && port <= f) vus[port] = 1
            }
            END { print length(vus) }')
        unite=""
        ;;

    *)
        echo "UNKNOWN - Limite inconnue : ${mode} (descripteurs, processus, conntrack, ports)"
        exit $UNKNOWN
        ;;
esac

# Certains noyaux fixent file-max à 2^63-1 : le rapport n'a alors aucun sens
if awk -v l="$limite" 'BEGIN{ exit !(l > 1000000000) }'; then
    echo "OK - ${libelle} : ${valeur} utilisé(s), aucune limite pratique côté noyau | 'utilise'=${valeur};;;0"
    exit $OK
fi
taux=$(awk -v v="${valeur:-0}" -v l="$limite" 'BEGIN{ printf "%.1f", v*100/l }')
restant=$(( limite - ${valeur:-0} ))
perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'utilise'=${valeur}${unite};;;0;${limite} 'disponible'=${restant};;;0"

if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${valeur}/${limite} (${taux}%), ${restant} restant(s) | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${valeur}/${limite} (${taux}%), ${restant} restant(s) | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${valeur}/${limite} (${taux}%), ${restant} restant(s) | ${perfdata}"
exit $OK
