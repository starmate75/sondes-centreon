#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_archivage.sh
# Description : Vérifie l'archivage des journaux WAL d'un serveur PostgreSQL :
#               archive_command en échec, segments en attente d'archivage
#               (fichiers .ready) et ancienneté du dernier segment archivé
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_archivage.sh <hote> [-p <port>] [-d <base>]
#               [-C <credentials>] [-w <segments>] [-c <segments>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'archivage WAL est ce qui permet la restauration à un instant donné
# (pgBackRest, Barman, WAL-G, archive_command maison). Quand archive_command
# échoue (dépôt plein, montage NFS perdu, clé S3 expirée), PostgreSQL garde
# chaque segment de 16 Mo dans pg_wal en attendant de pouvoir l'archiver :
# la sauvegarde n'est plus restaurable au-delà du dernier segment parti, et
# pg_wal grossit jusqu'à remplir le disque, ce qui ARRÊTE l'instance.
#
# Contrôles :
#   - dernier échec postérieur au dernier succès          → CRITICAL
#     (l'archivage est en échec en ce moment même)
#   - segments en attente (archive_status/*.ready) ≥ -w / -c → WARNING / CRITICAL
#     (défaut 10 / 50, soit 160 Mo / 800 Mo de retard)
# L'âge du dernier segment archivé est donné à titre indicatif : sur une base
# peu active sans archive_timeout, aucun segment ne se remplit pendant des
# heures, et l'âge seul donnerait de faux positifs. C'est le nombre de
# segments en attente qui dit si l'archivage suit.
# archive_mode = off → UNKNOWN. Sur un standby (archive_mode = on), rien
# n'est archivé : seul archive_mode = always est contrôlé.
#
# Rôle requis : pg_monitor (pg_ls_archive_statusdir, PostgreSQL 12 et plus).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local :
#   ./check_bdd_postgres_archivage.sh /var/run/postgresql
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_archivage.sh $HOSTADDRESS$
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
seuil_warning=10
seuil_critical=50
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Segments WAL en attente d'archivage avant WARNING (défaut 10)
  -c  Segments WAL en attente d'archivage avant CRITICAL (défaut 50)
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

mode=$(requete "$base" "SELECT current_setting('archive_mode'), pg_is_in_recovery()") || echec_connexion "$mode"
IFS="$SEP" read -r archive_mode en_recuperation <<< "$mode"
prefixe="PostgreSQL ${hote}:${port}"
[[ -n "$archive_mode" ]] || { echo "UNKNOWN - ${prefixe} : réponse vide"; exit $UNKNOWN; }
[[ "$archive_mode" == "off" ]] && { echo "UNKNOWN - ${prefixe} : archivage WAL désactivé (archive_mode = off)"; exit $UNKNOWN; }
if [[ "$en_recuperation" == "t" && "$archive_mode" != "always" ]]; then
    echo "OK - ${prefixe} : standby, l'archivage est assuré par le primaire (archive_mode = ${archive_mode})"
    exit $OK
fi

sql="
SELECT a.archived_count, a.failed_count, COALESCE(a.last_archived_wal, ''),
       COALESCE(extract(epoch FROM now() - a.last_archived_time)::bigint, -1),
       COALESCE(a.last_failed_wal, ''), COALESCE(to_char(a.last_failed_time, 'DD/MM HH24:MI:SS'), ''),
       (a.last_failed_time IS NOT NULL AND (a.last_archived_time IS NULL OR a.last_failed_time > a.last_archived_time)),
       (SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready')
  FROM pg_stat_archiver a"
resultat=$(requete "$base" "$sql") || echec_connexion "$resultat"
IFS="$SEP" read -r archives echecs dernier_wal age dernier_echec date_echec en_echec en_attente <<< "$resultat"
[[ "$en_attente" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${prefixe} : statistiques d'archivage illisibles"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

[[ "$en_echec" == "t" ]] && signaler $CRITICAL "archive_command en échec (dernière tentative sur ${dernier_echec} le ${date_echec})"
if (( en_attente >= seuil_critical )); then
    signaler $CRITICAL "${en_attente} segment(s) WAL en attente d'archivage ($((en_attente * 16)) Mo)"
elif (( en_attente >= seuil_warning )); then
    signaler $WARNING "${en_attente} segment(s) WAL en attente d'archivage ($((en_attente * 16)) Mo)"
fi

texte_age="jamais"
(( age >= 0 )) && texte_age="il y a $((age / 60)) min"
perfdata="'en_attente'=${en_attente};${seuil_warning};${seuil_critical};0 'echecs'=${echecs}c;;;0 'archives'=${archives}c;;;0"
(( age >= 0 )) && perfdata+=" 'age_dernier_archive'=${age}s;;;0"
texte_ok="archivage à jour, ${en_attente} segment(s) en attente, dernier archivé ${dernier_wal:-aucun} ${texte_age}"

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
