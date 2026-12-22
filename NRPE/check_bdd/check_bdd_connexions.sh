#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_connexions.sh
# Description : Mesure le taux d'occupation du pool de connexions d'un moteur
#               MySQL/MariaDB ou PostgreSQL : connexions actives rapportées au
#               maximum autorisé, et connexions refusées depuis le démarrage
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_connexions.sh -m <mysql|postgres> [-H <hote>] [-P <port>]
#               [-u <utilisateur>] [-p <motdepasse>] [-S <socket>] [-D <defaults_file>]
#               [-d <base>] [-w <warn_%>] [-c <crit_%>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

moteur=""
hote=""
port=""
utilisateur=""
motdepasse=""
socket=""
defaults_file=""
base=""
seuil_warning=80
seuil_critical=90
libelle=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mysql|postgres> [options]

  -m  Moteur : mysql (MySQL/MariaDB) ou postgres (obligatoire)
  -H  Hôte
  -P  Port
  -u  Utilisateur
  -p  Mot de passe (préférer -D en MySQL, ~/.pgpass en PostgreSQL)
  -S  Socket Unix (MySQL)
  -D  Fichier de type my.cnf contenant les identifiants (MySQL)
  -d  Base de connexion (PostgreSQL, défaut postgres)
  -w  Seuil warning en pourcentage d'occupation (défaut 80)
  -c  Seuil critical en pourcentage d'occupation (défaut 90)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "m:H:P:u:p:S:D:d:w:c:l:t:h" opt; do
    case $opt in
        m) moteur="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        S) socket="$OPTARG" ;;
        D) defaults_file="$OPTARG" ;;
        d) base="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$moteur" ]] && { echo "UNKNOWN - Moteur manquant (-m)"; exit $UNKNOWN; }

case "$moteur" in
    mysql)
        [[ -z "$libelle" ]] && libelle="Connexions MySQL"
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
                ('Threads_connected','Threads_running','Max_used_connections','Aborted_connects','Connection_errors_max_connections');
                SHOW GLOBAL VARIABLES WHERE Variable_name = 'max_connections';" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        valeur() { echo "$sortie" | awk -v cle="$1" '$1 == cle { print $2 }' | head -1; }

        actives=$(valeur Threads_connected)
        actives_reelles=$(valeur Threads_running)
        maximum=$(valeur max_connections)
        pic=$(valeur Max_used_connections)
        refusees=$(valeur Connection_errors_max_connections)

        [[ -z "$actives" || -z "$maximum" || "$maximum" -eq 0 ]] && \
            { echo "UNKNOWN - ${libelle} : statistiques illisibles"; exit $UNKNOWN; }

        taux=$(awk -v a="$actives" -v m="$maximum" 'BEGIN{ printf "%.1f", a*100/m }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'connexions'=${actives};;;0;${maximum} 'connexions_actives'=${actives_reelles:-0};;;0 'pic_connexions'=${pic:-0};;;0;${maximum} 'refusees_saturation'=${refusees:-0};;;0"
        complement="${actives}/${maximum} connexions, pic ${pic:-?}"
        ;;

    postgres)
        [[ -z "$libelle" ]] && libelle="Connexions PostgreSQL"
        command -v psql >/dev/null 2>&1 || { echo "UNKNOWN - psql introuvable"; exit $UNKNOWN; }
        [[ -z "$base" ]] && base="postgres"

        arguments=(-t -A -F' ' -q)
        [[ -n "$hote"        ]] && arguments+=(-h "$hote")
        [[ -n "$port"        ]] && arguments+=(-p "$port")
        [[ -n "$utilisateur" ]] && arguments+=(-U "$utilisateur")
        [[ -n "$motdepasse"  ]] && export PGPASSWORD="$motdepasse"

        sortie=$(timeout "$delai" psql "${arguments[@]}" -d "$base" -c \
            "SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'),
                    (SELECT setting::int FROM pg_settings WHERE name='max_connections'),
                    (SELECT count(*) FROM pg_stat_activity WHERE state='active');" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        read -r actives maximum actives_reelles <<< "$(echo "$sortie" | tr -s ' ' | head -1)"
        [[ -z "$actives" || -z "$maximum" || "$maximum" -eq 0 ]] && \
            { echo "UNKNOWN - ${libelle} : statistiques illisibles"; exit $UNKNOWN; }

        taux=$(awk -v a="$actives" -v m="$maximum" 'BEGIN{ printf "%.1f", a*100/m }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'connexions'=${actives};;;0;${maximum} 'connexions_actives'=${actives_reelles:-0};;;0"
        complement="${actives}/${maximum} connexions"
        ;;

    *)
        echo "UNKNOWN - Moteur inconnu : ${moteur} (mysql, postgres)"
        exit $UNKNOWN
        ;;
esac

if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${taux}% du pool utilisé (${complement}) | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${taux}% du pool utilisé (${complement}) | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${taux}% du pool utilisé (${complement}) | ${perfdata}"
exit $OK
