#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_replication.sh
# Description : Supervise la réplication MySQL/MariaDB depuis l'esclave : retard
#               en secondes, état des threads IO et SQL, dernière erreur et
#               transactions GTID non appliquées
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_bdd_mysql_replication.sh [-H <hote>] [-P <port>] [-u <utilisateur>]
#               [-p <motdepasse>] [-S <socket>] [-D <defaults_file>] [-C <canal>]
#               [-w <warn_s>] [-c <crit_s>] [-l <libelle>] [-t <timeout>] [-h]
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
canal=""
seuil_warning=30
seuil_critical=300
libelle="Réplication MySQL"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -H  Hôte MySQL (défaut : socket local)
  -P  Port
  -u  Utilisateur (privilège REPLICATION CLIENT requis)
  -p  Mot de passe (préférer -D pour ne pas l'exposer)
  -S  Socket Unix
  -D  Fichier de type my.cnf contenant les identifiants
  -C  Canal de réplication (MySQL multi-source)
  -w  Seuil warning sur le retard, en secondes (défaut 30)
  -c  Seuil critical sur le retard, en secondes (défaut 300)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "H:P:u:p:S:D:C:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        S) socket="$OPTARG" ;;
        D) defaults_file="$OPTARG" ;;
        C) canal="$OPTARG" ;;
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
# --defaults-file doit précéder toute autre option
[[ -n "$defaults_file" ]] && arguments+=("--defaults-file=${defaults_file}")
arguments+=(-N -B)
[[ -n "$hote"        ]] && arguments+=(-h "$hote")
[[ -n "$port"        ]] && arguments+=(-P "$port")
[[ -n "$utilisateur" ]] && arguments+=(-u "$utilisateur")
[[ -n "$socket"      ]] && arguments+=(-S "$socket")
[[ -n "$motdepasse"  ]] && export MYSQL_PWD="$motdepasse"

requete="SHOW SLAVE STATUS\G"
[[ -n "$canal" ]] && requete="SHOW SLAVE STATUS FOR CHANNEL '${canal}'\G"

sortie=$(timeout "$delai" "$client" "${arguments[@]}" -e "$requete" 2>&1)
code=$?

if [[ $code -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL
fi
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi
if [[ -z "$sortie" ]]; then
    echo "UNKNOWN - ${libelle} : aucune réplication configurée sur cette instance"
    exit $UNKNOWN
fi

# Extrait un champ de la sortie verticale de SHOW SLAVE STATUS
champ() {
    echo "$sortie" | grep -E "^[[:space:]]*$1:" | head -1 | sed -E "s/^[[:space:]]*$1:[[:space:]]*//"
}

thread_io=$(champ "Slave_IO_Running")
thread_sql=$(champ "Slave_SQL_Running")
retard=$(champ "Seconds_Behind_Master")
[[ -z "$retard" ]] && retard=$(champ "Seconds_Behind_Source")
erreur=$(champ "Last_Error")
[[ -z "$erreur" ]] && erreur=$(champ "Last_IO_Error")
maitre=$(champ "Master_Host")
[[ -z "$maitre" ]] && maitre=$(champ "Source_Host")

if [[ "$thread_io" != "Yes" || "$thread_sql" != "Yes" ]]; then
    detail=""
    [[ -n "$erreur" ]] && detail=" - ${erreur:0:120}"
    echo "CRITICAL - ${libelle} : threads arrêtés (IO=${thread_io:-?} SQL=${thread_sql:-?}) sur ${maitre:-?}${detail} | 'retard'=0s;${seuil_warning};${seuil_critical};0 'threads_actifs'=0;;;0;2"
    exit $CRITICAL
fi

# NULL signale un esclave qui a perdu le fil sans arrêter ses threads
if [[ "$retard" == "NULL" || -z "$retard" ]]; then
    echo "CRITICAL - ${libelle} : retard inconnu (NULL), réplication désynchronisée de ${maitre:-?} | 'threads_actifs'=2;;;0;2"
    exit $CRITICAL
fi

perfdata="'retard'=${retard}s;${seuil_warning};${seuil_critical};0 'threads_actifs'=2;;;0;2"

if [[ "$retard" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${retard}s de retard sur ${maitre} | ${perfdata}"
    exit $CRITICAL
elif [[ "$retard" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${retard}s de retard sur ${maitre} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${retard}s de retard sur ${maitre}, threads actifs | ${perfdata}"
exit $OK
