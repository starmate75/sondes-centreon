#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_binlog.sh
# Description : Surveille les journaux binaires de MySQL/MariaDB : purge
#               automatique configurée, volume total des binlogs, transactions
#               débordant du cache binlog sur disque, et format de
#               journalisation
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mysql_binlog.sh <hote> [-p <port>] [-C <credentials>]
#               [-w <Mo>] [-c <Mo>] [-d <%>] [-r] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans purge automatique (expire_logs_days = 0 et binlog_expire_logs_seconds
# = 0, la valeur par défaut de MariaDB avant 10.6 et de bien des
# installations migrées), les binlogs s'accumulent jusqu'à remplir le
# disque : le serveur se fige alors sur « Waiting for disk space », toutes
# les écritures en attente. → WARNING tant que la purge n'est pas configurée.
#
# Contrôles :
#   - binlog désactivé                         → UNKNOWN
#   - aucune purge automatique                 → WARNING
#   - volume des binlogs ≥ -w / -c Mo          (désactivé par défaut : il
#     dépend de l'activité et du disque ; la perfdata suffit au graphe)
#   - transactions débordant sur disque ≥ -d % (défaut 10) : binlog_cache_size
#     trop petit, chaque grosse transaction écrit un fichier temporaire
#   - format différent de ROW avec -r          → WARNING (réplication
#     STATEMENT non déterministe, incompatible avec Galera et le CDC)
#
# Droit requis : REPLICATION CLIENT (SHOW BINARY LOGS), ou BINLOG MONITOR
# sur MariaDB 10.5 et plus.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mysql_credentials.cnf, au
# format my.cnf ; absent = ~/.my.cnf du compte, ou socket avec unix_socket) :
#   [client]
#   user=supervision
#   password=...
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle simple :
#   ./check_bdd_mysql_binlog.sh /var/run/mysqld/mysqld.sock
#
#   Disque binlog de 100 Go, format ROW exigé :
#   ./check_bdd_mysql_binlog.sh 10.32.72.41 -w 60000 -c 85000 -r
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mysql_binlog.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=3306
fichier_creds="/etc/centreon/mysql_credentials.cnf"
creds_explicite=0
volume_warning=""
volume_critical=""
debordement_max=10
exiger_row=0
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 3306)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/mysql_credentials.cnf)
  -w  Volume des binlogs avant WARNING, en Mo (défaut : pas d'alerte)
  -c  Volume des binlogs avant CRITICAL, en Mo (défaut : pas d'alerte)
  -d  Part des transactions débordant du cache binlog avant WARNING, en % (défaut 10)
  -r  Exiger binlog_format = ROW
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:d:rt:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) volume_warning="$OPTARG" ;;
        c) volume_critical="$OPTARG" ;;
        d) debordement_max="$OPTARG" ;;
        r) exiger_row=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument : adresse, localhost ou chemin du socket)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }

client=""
for candidat in mariadb mysql; do
    command -v "$candidat" >/dev/null 2>&1 && { client="$candidat"; break; }
done
[[ -z "$client" ]] && { echo "UNKNOWN - Aucun client mariadb/mysql trouvé"; exit $UNKNOWN; }

# --defaults-file doit précéder toute autre option du client
arguments=()
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    arguments+=("--defaults-file=${fichier_creds}")
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
arguments+=(-N -B --connect-timeout="$delai")
if [[ "$hote" == /* ]]; then
    arguments+=(-S "$hote")
else
    arguments+=(-h "$hote" -P "$port")
fi

# Exécute une requête ; sortie brute, une ligne par enregistrement, colonnes
# séparées par une tabulation (les champs vides sont rendus « NULL » ou ""
# selon la requête : chaque sonde n'en lit jamais deux vides d'affilée)
requete() {
    timeout -k 2 $((delai + 5)) "$client" "${arguments[@]}" -e "$1" 2>&1
}

# Sort en CRITICAL avec la première ligne d'erreur du client
echec_connexion() {
    [[ -z "$1" ]] && set -- "aucune réponse dans le délai imparti"
    echo "CRITICAL - ${moteur:-${libelle_moteur:-MySQL}} ${hote}${port_affiche} : $( (grep -m1 '^ERROR' <<< "$1" || head -1 <<< "$1") | sed -E 's/^(mysql|mariadb|ERROR [0-9]+ \([0-9A-Z]+\)): ?//; s/^ERROR [0-9]+ \([0-9A-Z]+\)( at line [0-9]+)?: //' | cut -c1-150)"
    exit $CRITICAL
}

port_affiche=":${port}"
[[ "$hote" == /* ]] && port_affiche=""
version_texte=$(requete "SELECT VERSION()") || echec_connexion "$version_texte"
[[ "$version_texte" =~ ^[0-9]+\. ]] || { echo "UNKNOWN - ${hote}${port_affiche} : réponse inattendue à SELECT VERSION()"; exit $UNKNOWN; }
moteur="MySQL"
[[ "$version_texte" == *MariaDB* ]] && moteur="MariaDB"

prefixe="${moteur} ${hote}${port_affiche}"
variables=$(requete "SHOW GLOBAL VARIABLES WHERE Variable_name IN ('log_bin','binlog_format','expire_logs_days','binlog_expire_logs_seconds','binlog_cache_size')") || echec_connexion "$variables"
variable() { awk -v n="$1" '$1 == n { print $2 }' <<< "$variables"; }
[[ "$(variable log_bin)" != "ON" ]] && { echo "UNKNOWN - ${prefixe} : journalisation binaire désactivée (log_bin = OFF)"; exit $UNKNOWN; }

journaux=$(requete "SHOW BINARY LOGS") || echec_connexion "$journaux"
read -r nb_fichiers volume_mo <<< "$(awk -F '\t' '{ n++; s += $2 } END { printf "%d %d\n", n, s / 1048576 }' <<< "$journaux")"

statut=$(requete "SHOW GLOBAL STATUS WHERE Variable_name IN ('Binlog_cache_use','Binlog_cache_disk_use')") || echec_connexion "$statut"
cache_total=$(awk '$1 == "Binlog_cache_use" { print $2 }' <<< "$statut")
cache_disque=$(awk '$1 == "Binlog_cache_disk_use" { print $2 }' <<< "$statut")
debordement=0
(( ${cache_total:-0} > 0 )) && debordement=$((cache_disque * 100 / cache_total))

secondes=$(variable binlog_expire_logs_seconds)
jours=$(variable expire_logs_days)
retention="aucune purge automatique"
if [[ "${secondes:-0}" != "0" ]]; then
    retention="purge après $(LC_ALL=C awk -v s="$secondes" 'BEGIN { printf "%g", s / 86400 }') j"
elif [[ -n "$jours" && "$jours" != "0" && "$jours" != "0.000000" ]]; then
    retention="purge après $(LC_ALL=C awk -v j="$jours" 'BEGIN { printf "%g", j }') j"
fi
format=$(variable binlog_format)

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

[[ "$retention" == "aucune purge automatique" ]] && signaler $WARNING "aucune purge automatique des binlogs (binlog_expire_logs_seconds / expire_logs_days à 0), ${volume_mo} Mo accumulés"
if [[ -n "$volume_critical" ]] && (( volume_mo >= volume_critical )); then
    signaler $CRITICAL "binlogs ${volume_mo} Mo sur ${nb_fichiers} fichier(s)"
elif [[ -n "$volume_warning" ]] && (( volume_mo >= volume_warning )); then
    signaler $WARNING "binlogs ${volume_mo} Mo sur ${nb_fichiers} fichier(s)"
fi
(( ${cache_total:-0} >= 100 && debordement >= debordement_max )) && signaler $WARNING "${debordement} % des transactions débordent du cache binlog sur disque (binlog_cache_size $(variable binlog_cache_size))"
(( exiger_row == 1 )) && [[ "$format" != "ROW" ]] && signaler $WARNING "binlog_format ${format} (ROW exigé)"

perfdata="'volume'=${volume_mo}MB;${volume_warning};${volume_critical};0 'fichiers'=${nb_fichiers};;;0 'debordement_cache'=${debordement}%;${debordement_max};;0;100"
texte_ok="${nb_fichiers} binlog(s), ${volume_mo} Mo, ${retention}, format ${format}"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
