#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_requetes_lentes.sh
# Description : Détecte ce qui bloque une base MySQL/MariaDB ou PostgreSQL :
#               requêtes anormalement longues, transactions ouvertes sans fin et
#               sessions en attente d'un verrou
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_requetes_lentes.sh -m <mysql|postgres> -M <requetes|verrous|transactions>
#               [-H <hote>] [-P <port>] [-u <utilisateur>] [-p <motdepasse>]
#               [-S <socket>] [-D <defaults_file>] [-d <base>] [-s <secondes>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

moteur=""
mode="requetes"
hote=""
port=""
utilisateur=""
motdepasse=""
socket=""
defaults_file=""
base=""
duree_mini=60
seuil_warning=1
seuil_critical=5
libelle=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mysql|postgres> -M <mode> [options]

  -m  Moteur : mysql (MySQL/MariaDB) ou postgres (obligatoire)
  -M  Mode :
        requetes      requêtes en cours depuis plus de -s secondes (défaut)
        verrous       sessions bloquées en attente d'un verrou
        transactions  transactions ouvertes depuis plus de -s secondes
  -H  Hôte
  -P  Port
  -u  Utilisateur
  -p  Mot de passe (préférer -D en MySQL, ~/.pgpass en PostgreSQL)
  -S  Socket Unix (MySQL)
  -D  Fichier de type my.cnf contenant les identifiants (MySQL)
  -d  Base de connexion (PostgreSQL, défaut postgres)
  -s  Durée minimale en secondes pour qu'une requête soit jugée lente (défaut 60)
  -w  Seuil warning en nombre de requêtes (défaut 1)
  -c  Seuil critical en nombre de requêtes (défaut 5)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "m:M:H:P:u:p:S:D:d:s:w:c:l:t:h" opt; do
    case $opt in
        m) moteur="$OPTARG" ;;
        M) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        S) socket="$OPTARG" ;;
        D) defaults_file="$OPTARG" ;;
        d) base="$OPTARG" ;;
        s) duree_mini="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$moteur" ]] && { echo "UNKNOWN - Moteur manquant (-m)"; exit $UNKNOWN; }
case "$mode" in
    requetes|verrous|transactions) ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (requetes, verrous, transactions)"; exit $UNKNOWN ;;
esac

case "$moteur" in
    mysql)
        [[ -z "$libelle" ]] && libelle="Requêtes MySQL"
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

        case "$mode" in
            requetes)
                # La première instruction échoue sans le droit PROCESS, qui sinon ne montrerait que nos propres requêtes
                requete="SELECT COUNT(*) INTO @lisible FROM information_schema.INNODB_TRX;
                        SELECT COUNT(*), IFNULL(MAX(TIME),0), IFNULL(GROUP_CONCAT(CONCAT(USER,'@',SUBSTRING_INDEX(HOST,':',1),':',TIME,'s') ORDER BY TIME DESC SEPARATOR ' / '),'')
                          FROM information_schema.PROCESSLIST
                         WHERE COMMAND NOT IN ('Sleep','Daemon') AND COMMAND NOT LIKE 'Binlog Dump%'
                           AND USER NOT IN ('system user','event_scheduler')
                           AND TIME >= ${duree_mini} AND ID != CONNECTION_ID();"
                ;;
            transactions)
                requete="SELECT COUNT(*), IFNULL(MAX(TIMESTAMPDIFF(SECOND, trx_started, NOW())),0), IFNULL(GROUP_CONCAT(CONCAT(trx_mysql_thread_id,':',TIMESTAMPDIFF(SECOND, trx_started, NOW()),'s') SEPARATOR ' / '),'')
                          FROM information_schema.INNODB_TRX
                         WHERE TIMESTAMPDIFF(SECOND, trx_started, NOW()) >= ${duree_mini};"
                ;;
            verrous)
                # Verrous de métadonnées dans PROCESSLIST, verrous de ligne dans INNODB_TRX seulement
                requete="SELECT COUNT(*), IFNULL(MAX(duree),0), IFNULL(GROUP_CONCAT(CONCAT(id,':',duree,'s') SEPARATOR ' / '),'')
                          FROM (SELECT id, MAX(duree) AS duree FROM (
                                SELECT ID AS id, TIME AS duree FROM information_schema.PROCESSLIST
                                 WHERE STATE LIKE '%lock%' AND COMMAND NOT IN ('Sleep','Daemon') AND USER <> 'system user'
                                UNION ALL
                                SELECT trx_mysql_thread_id, TIMESTAMPDIFF(SECOND, trx_wait_started, NOW())
                                  FROM information_schema.INNODB_TRX WHERE trx_state = 'LOCK WAIT') attentes
                                GROUP BY id) sessions;"
                ;;
        esac

        sortie=$(timeout "$delai" "$client" "${arguments[@]}" -e "$requete" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 && "$sortie" == *"PROCESS"* ]]; then
            echo "UNKNOWN - ${libelle} : le compte n'a pas le droit PROCESS, les autres sessions lui sont cachées"; exit $UNKNOWN
        fi
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        IFS=$'\t' read -r nombre duree_max detail <<< "$(echo "$sortie" | head -1)"
        ;;

    postgres)
        [[ -z "$libelle" ]] && libelle="Requêtes PostgreSQL"
        command -v psql >/dev/null 2>&1 || { echo "UNKNOWN - psql introuvable"; exit $UNKNOWN; }
        [[ -z "$base" ]] && base="postgres"

        arguments=(-t -A -F$'\t' -q)
        [[ -n "$hote"        ]] && arguments+=(-h "$hote")
        [[ -n "$port"        ]] && arguments+=(-p "$port")
        [[ -n "$utilisateur" ]] && arguments+=(-U "$utilisateur")
        [[ -n "$motdepasse"  ]] && export PGPASSWORD="$motdepasse"

        case "$mode" in
            requetes)
                requete="SELECT COUNT(*), COALESCE(MAX(EXTRACT(EPOCH FROM (now()-query_start)))::int,0),
                                COALESCE(string_agg(usename||'@'||datname||':'||EXTRACT(EPOCH FROM (now()-query_start))::int||'s', ' / '),'')
                           FROM pg_stat_activity
                          WHERE state='active' AND pid != pg_backend_pid()
                            AND EXTRACT(EPOCH FROM (now()-query_start)) >= ${duree_mini};"
                ;;
            transactions)
                requete="SELECT COUNT(*), COALESCE(MAX(EXTRACT(EPOCH FROM (now()-xact_start)))::int,0),
                                COALESCE(string_agg(usename||':'||EXTRACT(EPOCH FROM (now()-xact_start))::int||'s', ' / '),'')
                           FROM pg_stat_activity
                          WHERE xact_start IS NOT NULL AND pid != pg_backend_pid()
                            AND EXTRACT(EPOCH FROM (now()-xact_start)) >= ${duree_mini};"
                ;;
            verrous)
                requete="SELECT COUNT(*), COALESCE(MAX(EXTRACT(EPOCH FROM (now()-query_start)))::int,0),
                                COALESCE(string_agg(usename||':'||EXTRACT(EPOCH FROM (now()-query_start))::int||'s', ' / '),'')
                           FROM pg_stat_activity
                          WHERE wait_event_type='Lock' AND pid != pg_backend_pid();"
                ;;
        esac

        sortie=$(timeout "$delai" psql "${arguments[@]}" -d "$base" -c "$requete" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        # Sans pg_read_all_stats, l'état des sessions des autres comptes est masqué
        lisible=$(timeout "$delai" psql "${arguments[@]}" -d "$base" -c "SELECT pg_has_role(current_user, 'pg_read_all_stats', 'USAGE');" 2>/dev/null | head -1)
        [[ "$lisible" == "f" ]] && { echo "UNKNOWN - ${libelle} : le compte doit avoir le rôle pg_monitor, les autres sessions lui sont masquées"; exit $UNKNOWN; }

        IFS=$'\t' read -r nombre duree_max detail <<< "$(echo "$sortie" | head -1)"
        ;;

    *)
        echo "UNKNOWN - Moteur inconnu : ${moteur} (mysql, postgres)"
        exit $UNKNOWN
        ;;
esac

[[ -z "$nombre" ]] && { echo "UNKNOWN - ${libelle} : résultat illisible"; exit $UNKNOWN; }
nombre=${nombre//[^0-9]/}
duree_max=${duree_max//[^0-9]/}
[[ -z "$nombre" ]] && nombre=0
[[ -z "$duree_max" ]] && duree_max=0

perfdata="'requetes_lentes'=${nombre};${seuil_warning};${seuil_critical};0 'duree_max'=${duree_max}s;;;0"
complement=""
[[ -n "$detail" && "$nombre" -gt 0 ]] && complement=" - ${detail:0:150}"

case "$mode" in
    requetes)     sujet="requête(s) de plus de ${duree_mini}s"
                  sujet_aucun="aucune requête de plus de ${duree_mini}s" ;;
    transactions) sujet="transaction(s) ouverte(s) depuis plus de ${duree_mini}s"
                  sujet_aucun="aucune transaction ouverte depuis plus de ${duree_mini}s" ;;
    verrous)      sujet="session(s) en attente de verrou"
                  sujet_aucun="aucune session en attente de verrou" ;;
esac

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet}, la plus longue à ${duree_max}s${complement} | ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet}, la plus longue à ${duree_max}s${complement} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${sujet_aucun} | ${perfdata}"
exit $OK
