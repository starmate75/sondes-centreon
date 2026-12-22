#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_wraparound.sh
# Description : Surveille le risque de bouclage des identifiants de
#               transaction PostgreSQL (XID wraparound) et de multixact :
#               âge de datfrozenxid et de datminmxid de chaque base, rapporté
#               à la limite de 2^31 au-delà de laquelle PostgreSQL refuse
#               toute écriture
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_wraparound.sh <hote> [-p <port>] [-d <base>]
#               [-C <credentials>] [-w <%>] [-c <%>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les identifiants de transaction PostgreSQL sont des compteurs 32 bits qui
# bouclent. Le VACUUM « gèle » les vieilles lignes pour que le bouclage reste
# sans effet ; s'il ne passe plus (autovacuum bloqué par une transaction
# ouverte, table trop grosse, autovacuum désactivé), l'âge de la plus vieille
# transaction non gelée grimpe pendant des semaines, puis PostgreSQL se met
# en lecture seule pour protéger les données : « database is not accepting
# commands to avoid wraparound data loss ». La sortie de cet état demande un
# VACUUM complet hors ligne, des heures d'arrêt sur une grosse base.
#
# Un âge qui oscille entre 0 et autovacuum_freeze_max_age (200 millions par
# défaut, soit 9 % de la limite) est normal. Défaut : WARNING à 40 %, CRITICAL
# à 60 % de 2^31, pour XID comme pour multixact. La base la plus exposée est
# nommée dans la sortie ; les tables à geler se trouvent ensuite par
# SELECT relname, age(relfrozenxid) FROM pg_class ORDER BY 2 DESC.
#
# Rôle requis : n'importe quel compte qui peut se connecter (pg_database
# est lisible de tous).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local par le socket Unix :
#   ./check_bdd_postgres_wraparound.sh /var/run/postgresql
#
#   Serveur distant :
#   ./check_bdd_postgres_wraparound.sh 10.32.72.219 -p 5432
#
#   --- Intégration NRPE ---
#   command[check_pg_wraparound]=/usr/lib/nagios/plugins/check_bdd_postgres_wraparound.sh /var/run/postgresql
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_pg_wraparound
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_wraparound.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
readonly LIMITE=2147483648

hote=""
port=5432
base="postgres"
fichier_creds="/etc/centreon/postgres_credentials.conf"
creds_explicite=0
seuil_warning=40
seuil_critical=60
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Âge avant WARNING, en % de 2^31 (défaut 40)
  -c  Âge avant CRITICAL, en % de 2^31 (défaut 60)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:C:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument : adresse, localhost ou répertoire du socket)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }
command -v psql >/dev/null 2>&1 || { echo "UNKNOWN - psql introuvable (postgresql-client)"; exit $UNKNOWN; }

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
    [[ -n "${PGUSER:-}" ]] && export PGUSER
    [[ -n "${PGPASSWORD:-}" ]] && export PGPASSWORD
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

# Exécute une requête SQL ; champs séparés par 0x1f, une tabulation lue par
# read fusionnerait les champs vides
requete() {
    PGCONNECT_TIMEOUT="$delai" timeout -k 2 $((delai + 5)) psql -X -q -t -A -F "$SEP" -v ON_ERROR_STOP=1 \
        -h "$hote" -p "$port" -d "$1" -c "$2" 2>&1
}

# Sort en CRITICAL avec la première ligne d'erreur de psql
echec_connexion() {
    [[ -z "$1" ]] && set -- "aucune réponse dans le délai imparti"
    echo "CRITICAL - PostgreSQL ${hote}:${port} : $(head -1 <<< "$1" | sed -E 's/^(psql: )?(error: )?//' | cut -c1-150)"
    exit $CRITICAL
}

resultat=$(requete "$base" "SELECT datname, age(datfrozenxid), mxid_age(datminmxid) FROM pg_database WHERE datallowconn ORDER BY 2 DESC") || echec_connexion "$resultat"
[[ -n "$resultat" ]] || { echo "UNKNOWN - PostgreSQL ${hote}:${port} : réponse vide"; exit $UNKNOWN; }

xid_max=-1; base_xid=""
mxid_max=-1; base_mxid=""
nb_bases=0
while IFS="$SEP" read -r nom age_xid age_mxid; do
    [[ -z "$nom" ]] && continue
    nb_bases=$((nb_bases + 1))
    (( age_xid > xid_max )) && { xid_max=$age_xid; base_xid=$nom; }
    (( age_mxid > mxid_max )) && { mxid_max=$age_mxid; base_mxid=$nom; }
done <<< "$resultat"

pct_xid=$(LC_ALL=C awk -v a="$xid_max" -v l="$LIMITE" 'BEGIN { printf "%.1f", a * 100 / l }')
pct_mxid=$(LC_ALL=C awk -v a="$mxid_max" -v l="$LIMITE" 'BEGIN { printf "%.1f", a * 100 / l }')

# Compare un pourcentage décimal à un seuil
depasse() {
    LC_ALL=C awk -v v="$1" -v s="$2" 'BEGIN { exit !(v >= s) }'
}

perfdata="'age_xid'=${pct_xid}%;${seuil_warning};${seuil_critical};0;100 'age_multixact'=${pct_mxid}%;${seuil_warning};${seuil_critical};0;100 'xid'=${xid_max};;;0;${LIMITE}"
texte="XID ${pct_xid} % (${base_xid}), multixact ${pct_mxid} % (${base_mxid})"

if depasse "$pct_xid" "$seuil_critical" || depasse "$pct_mxid" "$seuil_critical"; then
    echo "CRITICAL - PostgreSQL ${hote}:${port} : bouclage proche, ${texte} de la limite, VACUUM FREEZE urgent | ${perfdata}"
    exit $CRITICAL
elif depasse "$pct_xid" "$seuil_warning" || depasse "$pct_mxid" "$seuil_warning"; then
    echo "WARNING - PostgreSQL ${hote}:${port} : gel en retard, ${texte} de la limite | ${perfdata}"
    exit $WARNING
fi
echo "OK - PostgreSQL ${hote}:${port} : ${nb_bases} base(s), ${texte} de la limite de bouclage | ${perfdata}"
exit $OK
