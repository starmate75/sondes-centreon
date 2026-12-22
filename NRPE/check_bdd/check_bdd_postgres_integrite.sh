#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_integrite.sh
# Description : Contrôle l'intégrité physique d'une instance PostgreSQL :
#               erreurs de somme de contrôle des pages (data checksums),
#               index invalides laissés par un CREATE INDEX CONCURRENTLY
#               interrompu, et activation des sommes de contrôle
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_bdd_postgres_integrite.sh <hote> [-p <port>] [-d <base>]
#               [-b <base_unique>] [-C <credentials>] [-s] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Avec les sommes de contrôle activées (initdb --data-checksums, défaut depuis
# PostgreSQL 18), chaque page lue est vérifiée : une erreur signifie qu'un
# bloc a été corrompu entre l'écriture et la lecture (disque, contrôleur,
# mémoire, stockage réseau). PostgreSQL le journalise et le compte dans
# pg_stat_database.checksum_failures, puis continue : sans supervision, la
# corruption reste invisible jusqu'au jour où la sauvegarde elle-même échoue.
# Toute erreur → CRITICAL ; la date de la dernière est donnée.
#
# Un CREATE INDEX CONCURRENTLY ou REINDEX CONCURRENTLY interrompu (annulation,
# perte de connexion, violation d'unicité) laisse un index marqué invalide :
# il n'accélère aucune requête mais est maintenu à chaque écriture, et un
# index unique invalide ne garantit plus rien. → WARNING, avec son nom.
#
# Sommes de contrôle désactivées : seuls les index sont contrôlés, et la
# sortie le dit ; -s exige leur activation (WARNING sinon).
#
# Rôle requis : pg_monitor et CONNECT sur chaque base.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les bases :
#   ./check_bdd_postgres_integrite.sh /var/run/postgresql
#
#   Exiger les sommes de contrôle :
#   ./check_bdd_postgres_integrite.sh 10.32.72.219 -s
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_integrite.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=5432
base="postgres"
base_unique=""
fichier_creds="/etc/centreon/postgres_credentials.conf"
creds_explicite=0
exiger_sommes=0
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion initiale (défaut postgres)
  -b  Ne contrôler que cette base (défaut : toutes)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -s  Exiger les sommes de contrôle des pages (WARNING si désactivées)
  -t  Délai maximum par requête en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:b:C:st:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        b) base_unique="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        s) exiger_sommes=1 ;;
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

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    if (( $1 == UNKNOWN )); then
        (( etat == OK )) && etat=$UNKNOWN
    elif (( etat == UNKNOWN || $1 > etat )); then
        etat=$1
    fi
    problemes+=("$2")
}

sommes=$(requete "$base" "SHOW data_checksums") || echec_connexion "$sommes"
erreurs_totales=0
if [[ "$sommes" == "on" ]]; then
    resultat=$(requete "$base" "SELECT COALESCE(datname, 'objets partagés'), checksum_failures, to_char(checksum_last_failure, 'DD/MM/YYYY HH24:MI') FROM pg_stat_database WHERE checksum_failures > 0") || echec_connexion "$resultat"
    while IFS="$SEP" read -r nom_base erreurs derniere; do
        [[ -z "$nom_base" ]] && continue
        erreurs_totales=$((erreurs_totales + erreurs))
        signaler $CRITICAL "${erreurs} page(s) corrompue(s) dans ${nom_base} (dernière le ${derniere})"
    done <<< "$resultat"
elif (( exiger_sommes == 1 )); then
    signaler $WARNING "sommes de contrôle des pages désactivées (corruption indétectable)"
fi

bases=$(lister_bases) || echec_connexion "$bases"
sql="SELECT format('%I.%I', n.nspname, c.relname), format('%I', t.relname), i.indisunique
       FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid
       JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE NOT i.indisvalid OR NOT i.indisready"
nb_invalides=0
while read -r nom_base; do
    [[ -z "$nom_base" ]] && continue
    resultat=$(requete "$nom_base" "$sql") || { signaler $UNKNOWN "base ${nom_base} illisible ($(head -1 <<< "$resultat" | cut -c1-80))"; continue; }
    while IFS="$SEP" read -r index table unique; do
        [[ -z "$index" ]] && continue
        nb_invalides=$((nb_invalides + 1))
        nature="index invalide"
        [[ "$unique" == "t" ]] && nature="index UNIQUE invalide"
        signaler $WARNING "${nature} ${nom_base}/${index} sur ${table}"
    done <<< "$resultat"
done <<< "$bases"

perfdata="'pages_corrompues'=${erreurs_totales};;0;0 'index_invalides'=${nb_invalides};0;;0"
prefixe="PostgreSQL ${hote}:${port}"
if [[ "$sommes" == "on" ]]; then
    texte_ok="aucune page corrompue, aucun index invalide"
else
    texte_ok="aucun index invalide (sommes de contrôle désactivées : corruption des pages non contrôlée)"
fi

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
