#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_horizon_xmin.sh
# Description : Trouve ce qui retient l'horizon xmin d'une instance
#               PostgreSQL et empêche VACUUM de nettoyer : session ou
#               transaction ouverte, transaction préparée (2PC) orpheline,
#               slot de réplication, standby en hot_standby_feedback
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_horizon_xmin.sh <hote> [-p <port>] [-d <base>]
#               [-C <credentials>] [-w <xid>] [-c <xid>] [-P <minutes>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# VACUUM ne peut supprimer une ligne morte que si plus aucune transaction ne
# peut encore la voir. La plus vieille transaction encore « visible » fixe
# l'horizon xmin de toute l'instance : tant qu'elle existe, les lignes mortes
# s'accumulent dans TOUTES les bases, les tables et les index gonflent, les
# requêtes ralentissent, et le gel des XID (wraparound) prend du retard.
# Le coupable est presque toujours l'un de ces quatre :
#   - une session « idle in transaction » oubliée par une application ;
#   - une transaction préparée (PREPARE TRANSACTION) jamais validée, qui
#     survit aux redémarrages et que personne ne voit dans pg_stat_activity ;
#   - un slot de réplication dont le consommateur a disparu ;
#   - un standby en hot_standby_feedback qui exécute une longue requête.
# La sonde mesure l'âge, en transactions, de chacun et nomme le plus ancien.
# Défaut : WARNING à 5 millions, CRITICAL à 20 millions de transactions de
# retard. Toute transaction préparée de plus de -P minutes (défaut 60) est
# signalée en WARNING quel que soit son âge en XID : en usage normal, une
# transaction à deux phases se termine en quelques secondes.
#
# Rôle requis : pg_monitor (requêtes des autres utilisateurs visibles).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local :
#   ./check_bdd_postgres_horizon_xmin.sh /var/run/postgresql
#
#   Base à forte écriture, seuils resserrés :
#   ./check_bdd_postgres_horizon_xmin.sh 10.32.72.219 -w 1000000 -c 5000000
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_horizon_xmin.sh $HOSTADDRESS$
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
seuil_warning=5000000
seuil_critical=20000000
prepare_minutes=60
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Retard de l'horizon avant WARNING, en transactions (défaut 5000000)
  -c  Retard de l'horizon avant CRITICAL, en transactions (défaut 20000000)
  -P  Âge d'une transaction préparée avant WARNING, en minutes (défaut 60)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:C:w:c:P:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        P) prepare_minutes="$OPTARG" ;;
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

# Une ligne par retenue : nature, âge en XID, description, âge en secondes
sql="
SELECT 'session', age(backend_xmin), format('pid %s %s@%s (%s depuis %s s)', pid, usename, datname, state,
       COALESCE(extract(epoch FROM now() - xact_start)::bigint, 0)), COALESCE(extract(epoch FROM now() - xact_start)::bigint, 0)
  FROM pg_stat_activity WHERE backend_xmin IS NOT NULL AND pid <> pg_backend_pid()
UNION ALL
SELECT 'preparee', age(transaction), format('transaction préparée %s (%s, %s)', gid, owner, database),
       extract(epoch FROM now() - prepared)::bigint
  FROM pg_prepared_xacts
UNION ALL
SELECT 'slot', GREATEST(COALESCE(age(xmin), 0), COALESCE(age(catalog_xmin), 0)),
       format('slot %s (%s, %s)', slot_name, slot_type, CASE WHEN active THEN 'actif' ELSE 'inactif' END), 0
  FROM pg_replication_slots WHERE xmin IS NOT NULL OR catalog_xmin IS NOT NULL
UNION ALL
SELECT 'standby', age(backend_xmin), format('standby %s (hot_standby_feedback)', COALESCE(application_name, client_addr::text)), 0
  FROM pg_stat_replication WHERE backend_xmin IS NOT NULL
ORDER BY 2 DESC"

resultat=$(requete "$base" "$sql") || echec_connexion "$resultat"
[[ -n "$resultat" ]] || { echo "UNKNOWN - PostgreSQL ${hote}:${port} : réponse vide"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

age_max=0
coupable="aucune transaction ancienne"
nb_preparees=0
while IFS="$SEP" read -r nature age description duree; do
    [[ -z "$nature" ]] && continue
    if (( age > age_max )); then
        age_max=$age
        coupable=$description
    fi
    if [[ "$nature" == "preparee" ]]; then
        nb_preparees=$((nb_preparees + 1))
        (( duree >= prepare_minutes * 60 )) && signaler $WARNING "${description} ouverte depuis $((duree / 60)) min"
    fi
done <<< "$resultat"

if (( age_max >= seuil_critical )); then
    signaler $CRITICAL "horizon xmin retenu de ${age_max} transactions par ${coupable}"
elif (( age_max >= seuil_warning )); then
    signaler $WARNING "horizon xmin retenu de ${age_max} transactions par ${coupable}"
fi

perfdata="'retard_horizon'=${age_max};${seuil_warning};${seuil_critical};0 'transactions_preparees'=${nb_preparees};;;0"
prefixe="PostgreSQL ${hote}:${port}"
texte_ok="horizon xmin à ${age_max} transactions (plus ancien : ${coupable})"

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
