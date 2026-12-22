#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_slots_retention.sh
# Description : Mesure le volume de WAL retenu par chaque slot de réplication
#               PostgreSQL (physique ou logique), l'état de réservation des
#               WAL (wal_status : extended, unreserved, lost) et la taille
#               totale de pg_wal
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_slots_retention.sh <hote> [-p <port>]
#               [-d <base>] [-C <credentials>] [-w <Mo>] [-c <Mo>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un slot garantit à son consommateur (standby, Debezium, réplication
# logique) que PostgreSQL gardera tous les WAL dont il a besoin. Si le
# consommateur disparaît, le slot reste, et pg_wal grossit sans limite
# jusqu'à remplir le disque et arrêter l'instance. Avec max_slot_wal_keep_size,
# PostgreSQL 13 et plus abandonnent le slot à la place : wal_status passe à
# « lost » et le consommateur doit être reconstruit de zéro.
# check_bdd_postgres_replication.sh signale déjà les slots inactifs ; cette
# sonde mesure ce qu'ils COÛTENT, actifs ou non : un slot logique actif mais
# trop lent retient autant qu'un slot abandonné.
#
# Contrôles :
#   - wal_status lost ou unreserved                → CRITICAL
#   - wal_status extended (au-delà de max_wal_size) → WARNING
#   - WAL retenu par un slot ≥ -w / -c Mo           → WARNING / CRITICAL (défaut 1024 / 10240)
# Sur un standby, la retenue est mesurée depuis la dernière position reçue.
#
# Rôle requis : pg_monitor (pg_ls_waldir).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local :
#   ./check_bdd_postgres_slots_retention.sh /var/run/postgresql
#
#   Disque WAL de 50 Go, alerte à 5 et 20 Go retenus :
#   ./check_bdd_postgres_slots_retention.sh 10.32.72.219 -w 5120 -c 20480
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_slots_retention.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=5432
base="postgres"
fichier_creds="/etc/centreon/postgres_credentials.conf"
creds_explicite=0
seuil_warning=1024
seuil_critical=10240
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  WAL retenu par un slot avant WARNING, en Mo (défaut 1024)
  -c  WAL retenu par un slot avant CRITICAL, en Mo (défaut 10240)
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

# Exécute une requête SQL dans une base ; champs séparés par 0x1f, une
# tabulation lue par read fusionnerait les champs vides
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

# Liste les bases ouvertes aux connexions, hors modèles, ou la seule base -b
lister_bases() {
    if [[ -n "${base_unique:-}" ]]; then
        echo "$base_unique"
        return 0
    fi
    requete "$base" "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1"
}

sql="
WITH position AS (
    SELECT CASE WHEN pg_is_in_recovery() THEN pg_last_wal_receive_lsn() ELSE pg_current_wal_lsn() END AS lsn
)
SELECT s.slot_name, s.slot_type, CASE WHEN s.active THEN 'actif' ELSE 'inactif' END,
       COALESCE(s.wal_status, ''),
       COALESCE((pg_wal_lsn_diff(p.lsn, s.restart_lsn) / 1048576)::bigint, -1)
  FROM pg_replication_slots s, position p
 ORDER BY 5 DESC"
resultat=$(requete "$base" "$sql") || echec_connexion "$resultat"
taille_wal=$(requete "$base" "SELECT (sum(size) / 1048576)::bigint FROM pg_ls_waldir()") || echec_connexion "$taille_wal"
[[ "$taille_wal" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - PostgreSQL ${hote}:${port} : taille des WAL illisible"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb_slots=0
retenue_max=0
while IFS="$SEP" read -r nom type activite statut retenu; do
    [[ -z "$nom" ]] && continue
    nb_slots=$((nb_slots + 1))
    case $statut in
        lost)       signaler $CRITICAL "slot ${nom} perdu (WAL supprimés, consommateur à reconstruire)" ;;
        unreserved) signaler $CRITICAL "slot ${nom} sur le point d'être perdu (wal_status unreserved)" ;;
        extended)   signaler $WARNING "slot ${nom} retient au-delà de max_wal_size" ;;
    esac
    (( retenu > retenue_max )) && retenue_max=$retenu
    if (( retenu >= seuil_critical )); then
        signaler $CRITICAL "slot ${nom} (${type}, ${activite}) retient ${retenu} Mo de WAL"
    elif (( retenu >= seuil_warning )); then
        signaler $WARNING "slot ${nom} (${type}, ${activite}) retient ${retenu} Mo de WAL"
    fi
done <<< "$resultat"

perfdata="'retenue_max'=${retenue_max}MB;${seuil_warning};${seuil_critical};0 'pg_wal'=${taille_wal:-0}MB;;;0 'slots'=${nb_slots};;;0"
prefixe="PostgreSQL ${hote}:${port}"
texte_ok="${nb_slots} slot(s), retenue maximale ${retenue_max} Mo, pg_wal ${taille_wal:-0} Mo"
(( nb_slots == 0 )) && texte_ok="aucun slot de réplication, pg_wal ${taille_wal:-0} Mo"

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
