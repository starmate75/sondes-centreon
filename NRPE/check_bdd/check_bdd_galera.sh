#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_galera.sh
# Description : Supervise un nœud de cluster Galera (MariaDB/Percona) : taille du
#               cluster, état de synchronisation, intégrité de la partition
#               (split-brain) et file de réception
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_bdd_galera.sh [-H <hote>] [-P <port>] [-u <utilisateur>]
#               [-p <motdepasse>] [-S <socket>] [-D <defaults_file>]
#               [-n <taille_attendue>] [-w <warn_file>] [-c <crit_file>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=""
utilisateur=""
motdepasse=""
socket=""
defaults_file=""
taille_attendue=""
seuil_warning=10
seuil_critical=100
libelle="Cluster Galera"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -H  Hôte MySQL (défaut : socket local)
  -P  Port
  -u  Utilisateur
  -p  Mot de passe (préférer -D)
  -S  Socket Unix
  -D  Fichier de type my.cnf contenant les identifiants
  -n  Nombre de nœuds attendu dans le cluster
  -w  Seuil warning sur la file de réception (défaut 10)
  -c  Seuil critical sur la file de réception (défaut 100)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "H:P:u:p:S:D:n:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        S) socket="$OPTARG" ;;
        D) defaults_file="$OPTARG" ;;
        n) taille_attendue="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

client=""
for candidat in mariadb mysql; do
    command -v "$candidat" >/dev/null 2>&1 && { client="$candidat"; break; }
done
[[ -z "$client" ]] && { echo "UNKNOWN - Aucun client mysql/mariadb trouvé"; exit $UNKNOWN; }

arguments=()
[[ -n "$defaults_file" ]] && arguments+=("--defaults-file=${defaults_file}")
arguments+=(-N -B)
[[ -n "$hote"        ]] && arguments+=(-h "$hote")
[[ -n "$port"        ]] && arguments+=(-P "$port")
[[ -n "$utilisateur" ]] && arguments+=(-u "$utilisateur")
[[ -n "$socket"      ]] && arguments+=(-S "$socket")
[[ -n "$motdepasse"  ]] && export MYSQL_PWD="$motdepasse"

sortie=$(timeout "$delai" "$client" "${arguments[@]}" \
    -e "SHOW GLOBAL STATUS WHERE Variable_name IN
        ('wsrep_cluster_size','wsrep_cluster_status','wsrep_local_state',
         'wsrep_local_state_comment','wsrep_connected','wsrep_ready',
         'wsrep_local_recv_queue_avg','wsrep_flow_control_paused',
         'wsrep_cluster_state_uuid','wsrep_local_send_queue_avg');
        SHOW GLOBAL VARIABLES WHERE Variable_name IN ('wsrep_on','wsrep_provider');" 2>&1)
code=$?

if [[ $code -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL
fi
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi
if [[ -z "$sortie" ]]; then
    echo "UNKNOWN - ${libelle} : Galera n'est pas actif sur cette instance"
    exit $UNKNOWN
fi

# Extrait la valeur d'une variable de statut wsrep
valeur() {
    echo "$sortie" | awk -v cle="$1" '$1 == cle { print $2 }' | head -1
}

# MariaDB expose les variables wsrep_* même sans Galera : c'est wsrep_on/provider qui tranche
actif=$(valeur wsrep_on)
fournisseur=$(valeur wsrep_provider)
if [[ "$actif" == "OFF" ]] || [[ -z "$fournisseur" || "$fournisseur" == "none" ]]; then
    echo "UNKNOWN - ${libelle} : Galera n'est pas activé sur cette instance (wsrep_on=${actif:-absent})"
    exit $UNKNOWN
fi

taille=$(valeur wsrep_cluster_size)
etat_cluster=$(valeur wsrep_cluster_status)
etat_local=$(valeur wsrep_local_state_comment)
connecte=$(valeur wsrep_connected)
pret=$(valeur wsrep_ready)
file_reception=$(valeur wsrep_local_recv_queue_avg)
pause_controle=$(valeur wsrep_flow_control_paused)

[[ -z "$taille" ]] && { echo "UNKNOWN - ${libelle} : Galera n'est pas actif sur cette instance"; exit $UNKNOWN; }

file_arrondie=$(awk -v v="${file_reception:-0}" 'BEGIN{ printf "%.2f", v }')
pause_arrondie=$(awk -v v="${pause_controle:-0}" 'BEGIN{ printf "%.4f", v }')
perfdata="'noeuds'=${taille};;;0 'file_reception'=${file_arrondie};${seuil_warning};${seuil_critical};0 'pause_controle_flux'=${pause_arrondie};;;0"

# Primary est le seul état de partition sain : tout le reste est un split-brain
if [[ "$etat_cluster" != "Primary" ]]; then
    echo "CRITICAL - ${libelle} : partition ${etat_cluster:-inconnue}, le nœud a perdu le quorum | ${perfdata}"
    exit $CRITICAL
fi
if [[ "$connecte" != "ON" || "$pret" != "ON" ]]; then
    echo "CRITICAL - ${libelle} : nœud non opérationnel (connected=${connecte:-?} ready=${pret:-?}) | ${perfdata}"
    exit $CRITICAL
fi
if [[ "$etat_local" != "Synced" ]]; then
    echo "WARNING - ${libelle} : nœud en état ${etat_local:-inconnu}, ${taille} nœud(s) | ${perfdata}"
    exit $WARNING
fi
if [[ -n "$taille_attendue" ]] && [[ "$taille" -ne "$taille_attendue" ]]; then
    echo "CRITICAL - ${libelle} : ${taille} nœud(s) au lieu de ${taille_attendue} attendus | ${perfdata}"
    exit $CRITICAL
fi

if awk -v v="$file_arrondie" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : file de réception à ${file_arrondie}, le nœud décroche | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$file_arrondie" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : file de réception à ${file_arrondie} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${taille} nœud(s), partition Primary, nœud Synced | ${perfdata}"
exit $OK
