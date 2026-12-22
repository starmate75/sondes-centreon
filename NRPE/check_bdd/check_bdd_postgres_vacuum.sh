#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_vacuum.sh
# Description : Détecte les tables PostgreSQL que l'autovacuum ne nettoie
#               plus : proportion de lignes mortes, date du dernier VACUUM,
#               autovacuum désactivé globalement ou par table, et workers
#               autovacuum tous occupés
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_bdd_postgres_vacuum.sh <hote> [-p <port>] [-d <base>]
#               [-b <base_unique>] [-C <credentials>] [-w <%>] [-c <%>]
#               [-m <lignes_mortes_min>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une table qui accumule les lignes mortes grossit sans fin : chaque UPDATE
# ou DELETE laisse l'ancienne version de la ligne sur le disque jusqu'au
# passage de VACUUM. L'autovacuum s'en charge seul... sauf quand il est
# désactivé sur la table (ALTER TABLE ... SET autovacuum_enabled = off,
# souvent posé lors d'un import et oublié), quand ses workers sont tous
# occupés sur de grosses tables, ou quand l'horizon xmin est retenu (voir
# check_bdd_postgres_horizon_xmin.sh).
#
# Une table est retenue si elle a au moins -m lignes mortes (défaut 10000,
# pour ignorer les petites tables où le ratio ne veut rien dire) et si ses
# lignes mortes dépassent -w / -c % de ses lignes vivantes (défaut 20 / 50).
# L'autovacuum se déclenche par défaut à 20 % : au-delà de 50 %, il ne passe
# plus. autovacuum = off dans la configuration → CRITICAL.
# Toutes les bases ouvertes aux connexions sont parcourues, sauf -b.
#
# Rôle requis : pg_monitor, avec le droit CONNECT sur chaque base.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les bases :
#   ./check_bdd_postgres_vacuum.sh /var/run/postgresql
#
#   Une seule base, tables d'au moins 100 000 lignes mortes :
#   ./check_bdd_postgres_vacuum.sh 10.32.72.219 -b appli -m 100000
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_vacuum.sh $HOSTADDRESS$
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
seuil_warning=20
seuil_critical=50
mortes_min=10000
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion initiale (défaut postgres)
  -b  Ne contrôler que cette base (défaut : toutes)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Lignes mortes avant WARNING, en % des lignes vivantes (défaut 20)
  -c  Lignes mortes avant CRITICAL, en % des lignes vivantes (défaut 50)
  -m  Nombre minimal de lignes mortes pour qu'une table compte (défaut 10000)
  -t  Délai maximum par requête en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:b:C:w:c:m:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        b) base_unique="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) mortes_min="$OPTARG" ;;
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

global=$(requete "$base" "SELECT current_setting('autovacuum'), current_setting('autovacuum_max_workers'), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'autovacuum worker')") || echec_connexion "$global"
IFS="$SEP" read -r autovacuum workers_max workers_actifs <<< "$global"
[[ "$autovacuum" != "on" ]] && signaler $CRITICAL "autovacuum désactivé dans la configuration"

bases=$(lister_bases) || echec_connexion "$bases"

sql="
SELECT format('%I.%I', s.schemaname, s.relname), s.n_dead_tup, s.n_live_tup,
       round(100.0 * s.n_dead_tup / GREATEST(s.n_live_tup, 1), 1),
       COALESCE(to_char(GREATEST(s.last_vacuum, s.last_autovacuum), 'DD/MM HH24:MI'), 'jamais'),
       COALESCE((SELECT 'off' FROM unnest(c.reloptions) o WHERE o = 'autovacuum_enabled=false' OR o = 'autovacuum_enabled=off'), 'on')
  FROM pg_stat_user_tables s JOIN pg_class c ON c.oid = s.relid
 WHERE s.n_dead_tup >= ${mortes_min}
 ORDER BY 4 DESC"

nb_tables=0
pire_ratio=0
desactivees=()
while read -r nom_base; do
    [[ -z "$nom_base" ]] && continue
    resultat=$(requete "$nom_base" "$sql") || { signaler $UNKNOWN "base ${nom_base} illisible ($(head -1 <<< "$resultat" | cut -c1-80))"; continue; }
    while IFS="$SEP" read -r table mortes vivantes ratio dernier autovac; do
        [[ -z "$table" ]] && continue
        [[ "$autovac" == "off" ]] && desactivees+=("${nom_base}/${table}")
        entier=${ratio%.*}
        (( entier > pire_ratio )) && pire_ratio=$entier
        if (( entier >= seuil_critical )); then
            nb_tables=$((nb_tables + 1))
            signaler $CRITICAL "${nom_base}/${table} : ${ratio} % de lignes mortes (${mortes}), dernier VACUUM ${dernier}"
        elif (( entier >= seuil_warning )); then
            nb_tables=$((nb_tables + 1))
            signaler $WARNING "${nom_base}/${table} : ${ratio} % de lignes mortes (${mortes}), dernier VACUUM ${dernier}"
        fi
    done <<< "$resultat"
done <<< "$bases"

(( ${#desactivees[@]} > 0 )) && signaler $WARNING "autovacuum désactivé sur ${desactivees[*]}"

perfdata="'tables_en_retard'=${nb_tables};;;0 'pire_ratio'=${pire_ratio}%;${seuil_warning};${seuil_critical};0 'workers_autovacuum'=${workers_actifs};;${workers_max};0;${workers_max}"
prefixe="PostgreSQL ${hote}:${port}"
texte_ok="aucune table en retard de VACUUM (pire ratio ${pire_ratio} %), ${workers_actifs}/${workers_max} worker(s) autovacuum actifs"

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
