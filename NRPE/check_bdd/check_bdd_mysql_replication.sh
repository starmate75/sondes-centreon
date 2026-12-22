#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_replication.sh
# Description : Supervise la réplication MySQL/MariaDB depuis l'esclave : retard
#               en secondes, état des threads IO et SQL, dernière erreur et
#               transactions GTID non appliquées
# Date        : 2026-12-22
# Version     : 1.1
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
# Pas de -N : le client omettrait les noms de champs de la sortie verticale
arguments+=(-B)
[[ -n "$hote"        ]] && arguments+=(-h "$hote")
[[ -n "$port"        ]] && arguments+=(-P "$port")
[[ -n "$utilisateur" ]] && arguments+=(-u "$utilisateur")
[[ -n "$socket"      ]] && arguments+=(-S "$socket")
[[ -n "$motdepasse"  ]] && export MYSQL_PWD="$motdepasse"

# MySQL 8.4 a retiré SHOW SLAVE STATUS ; seul MariaDB connaît SHOW ALL SLAVES STATUS
if [[ -n "$canal" ]]; then
    requetes=("SHOW REPLICA STATUS FOR CHANNEL '${canal}'\G" "SHOW SLAVE '${canal}' STATUS\G" "SHOW SLAVE STATUS FOR CHANNEL '${canal}'\G")
else
    requetes=("SHOW ALL SLAVES STATUS\G" "SHOW REPLICA STATUS\G" "SHOW SLAVE STATUS\G")
fi
for requete in "${requetes[@]}"; do
    sortie=$(timeout "$delai" "$client" "${arguments[@]}" -e "$requete" 2>&1)
    code=$?
    grep -q 'ERROR 1064' <<< "$sortie" || break
done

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

# Une ligne par canal : nom, thread IO, thread SQL, retard, maître, erreur (noms MariaDB et MySQL 8)
canaux=$(awk '
    function vider() {
        if (n) printf "%s\037%s\037%s\037%s\037%s\037%s\n", nom, io, sql, retard, maitre, (err != "" ? err : (errsql != "" ? errsql : errio))
        nom = io = sql = retard = maitre = err = errio = errsql = ""
    }
    /^\*+ [0-9]+\. row \*+$/ { vider(); n++; next }
    {
        i = index($0, ":"); if (!i) next
        cle = substr($0, 1, i - 1); gsub(/^ +| +$/, "", cle)
        val = substr($0, i + 1); gsub(/^ +| +$/, "", val)
        if (cle == "Connection_name" || cle == "Channel_Name") nom = val
        else if (cle ~ /^(Slave|Replica)_IO_Running$/) io = val
        else if (cle ~ /^(Slave|Replica)_SQL_Running$/) sql = val
        else if (cle ~ /^Seconds_Behind_(Master|Source)$/) retard = val
        else if (cle ~ /^(Master|Source)_Host$/) maitre = val
        else if (cle == "Last_Error") err = val
        else if (cle == "Last_IO_Error") errio = val
        else if (cle == "Last_SQL_Error") errsql = val
    }
    END { vider() }' <<< "$sortie")
[[ -z "$canaux" ]] && { echo "UNKNOWN - ${libelle} : réponse illisible ($(head -1 <<< "$sortie" | cut -c1-100))"; exit $UNKNOWN; }

nb=0; actifs=0; pire=0; pire_maitre=""; arrets=""
while IFS=$'\x1f' read -r nom thread_io thread_sql retard maitre erreur; do
    nb=$((nb + 1))
    [[ "$thread_io" == "Yes" ]] && actifs=$((actifs + 1))
    [[ "$thread_sql" == "Yes" ]] && actifs=$((actifs + 1))
    designation="${maitre:-?}${nom:+ (canal ${nom})}"
    if [[ "$thread_io" != "Yes" || "$thread_sql" != "Yes" ]]; then
        arrets+="threads arrêtés (IO=${thread_io:-?} SQL=${thread_sql:-?}) sur ${designation}${erreur:+ - ${erreur:0:120}} / "
    # NULL signale un esclave qui a perdu le fil sans arrêter ses threads
    elif [[ ! "$retard" =~ ^[0-9]+$ ]]; then
        arrets+="retard inconnu (NULL), réplication désynchronisée de ${designation} / "
    elif [[ "$retard" -gt "$pire" || -z "$pire_maitre" ]]; then
        pire=$retard; pire_maitre=$designation
    fi
done <<< "$canaux"

if [[ -n "$arrets" ]]; then
    arrets=$(tr '|' ' ' <<< "${arrets% / }")
    echo "CRITICAL - ${libelle} : ${arrets} | 'threads_actifs'=${actifs};;;0;$((nb * 2))"
    exit $CRITICAL
fi

perfdata="'retard'=${pire}s;${seuil_warning};${seuil_critical};0 'threads_actifs'=${actifs};;;0;$((nb * 2))"
if [[ "$pire" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${pire}s de retard sur ${pire_maitre} | ${perfdata}"
    exit $CRITICAL
elif [[ "$pire" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${pire}s de retard sur ${pire_maitre} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${pire}s de retard sur ${pire_maitre}, threads actifs | ${perfdata}"
exit $OK
