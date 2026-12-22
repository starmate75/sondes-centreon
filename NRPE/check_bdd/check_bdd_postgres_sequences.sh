#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_sequences.sh
# Description : Détecte les séquences PostgreSQL proches de leur valeur
#               maximale, en tenant compte du type de la colonne qu'elles
#               alimentent (une séquence bigint qui remplit une colonne
#               integer s'épuise à 2^31)
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_bdd_postgres_sequences.sh <hote> [-p <port>] [-d <base>]
#               [-b <base_unique>] [-C <credentials>] [-w <%>] [-c <%>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une clé primaire « serial » est un integer : elle s'arrête à 2 147 483 647.
# Le jour où la séquence l'atteint, chaque INSERT échoue (« nextval: reached
# maximum value » ou « integer out of range ») et l'application est à
# l'arrêt ; le passage de la colonne en bigint réécrit toute la table.
# Le piège classique : la séquence elle-même est en bigint (identity, ou
# séquence recréée), sa max_value est donc 9,2·10^18 et une supervision
# naïve de pg_sequences la voit à 0 %, alors que la colonne integer qu'elle
# remplit déborde à 2^31. La sonde retient la plus petite des deux limites :
# celle de la séquence et celle du type de la colonne propriétaire.
#
# Défaut : WARNING à 75 %, CRITICAL à 90 %. Toutes les bases ouvertes aux
# connexions sont parcourues, sauf -b. Les séquences à pas négatif et les
# séquences cycliques (CYCLE) sont ignorées.
#
# Rôle requis : pg_monitor et CONNECT sur chaque base (pg_sequences ne
# montre last_value qu'aux comptes qui ont le droit USAGE ou SELECT sur la
# séquence : sinon la séquence est comptée comme non lisible).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les bases :
#   ./check_bdd_postgres_sequences.sh /var/run/postgresql
#
#   --- Commande Centreon (exécution depuis le poller, une fois par jour) ---
#   $USER1$/check_bdd_postgres_sequences.sh $HOSTADDRESS$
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
seuil_warning=75
seuil_critical=90
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion initiale (défaut postgres)
  -b  Ne contrôler que cette base (défaut : toutes)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Consommation avant WARNING, en % de la limite (défaut 75)
  -c  Consommation avant CRITICAL, en % de la limite (défaut 90)
  -t  Délai maximum par requête en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:b:C:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        b) base_unique="$OPTARG" ;;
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

bases=$(lister_bases) || echec_connexion "$bases"
[[ -n "$bases" ]] || { echo "UNKNOWN - PostgreSQL ${hote}:${port} : aucune base accessible"; exit $UNKNOWN; }

# Limite effective : la plus petite de la séquence et du type de la colonne
# propriétaire (pg_depend 'a' = OWNED BY, 'i' = colonne identity)
sql="
SELECT format('%I.%I', s.schemaname, s.sequencename), s.last_value IS NULL,
       COALESCE(round(100.0 * s.last_value / LEAST(s.max_value,
           CASE format_type(a.atttypid, NULL) WHEN 'smallint' THEN 32767 WHEN 'integer' THEN 2147483647 ELSE s.max_value END), 2), 0),
       COALESCE(format('%I.%I', ct.relname, a.attname), ''), COALESCE(format_type(a.atttypid, NULL), '')
  FROM pg_sequences s
  JOIN pg_class cs ON cs.relname = s.sequencename
  JOIN pg_namespace n ON n.oid = cs.relnamespace AND n.nspname = s.schemaname
  LEFT JOIN pg_depend d ON d.objid = cs.oid AND d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')
  LEFT JOIN pg_class ct ON ct.oid = d.refobjid
  LEFT JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
 WHERE s.increment_by > 0 AND NOT s.cycle
 ORDER BY 3 DESC"

nb_sequences=0
illisibles=0
pire=0
pire_nom="aucune"
while read -r nom_base; do
    [[ -z "$nom_base" ]] && continue
    resultat=$(requete "$nom_base" "$sql") || { signaler $UNKNOWN "base ${nom_base} illisible ($(head -1 <<< "$resultat" | cut -c1-80))"; continue; }
    while IFS="$SEP" read -r sequence non_lisible pct colonne type; do
        [[ -z "$sequence" ]] && continue
        nb_sequences=$((nb_sequences + 1))
        [[ "$non_lisible" == "t" ]] && { illisibles=$((illisibles + 1)); continue; }
        entier=${pct%.*}
        if LC_ALL=C awk -v a="$pct" -v b="$pire" 'BEGIN { exit !(a > b) }'; then
            pire=$pct
            pire_nom="${nom_base}/${sequence}"
        fi
        cible=""
        [[ -n "$colonne" ]] && cible=" (colonne ${colonne} en ${type})"
        if (( entier >= seuil_critical )); then
            signaler $CRITICAL "${nom_base}/${sequence} à ${pct} % de sa limite${cible}"
        elif (( entier >= seuil_warning )); then
            signaler $WARNING "${nom_base}/${sequence} à ${pct} % de sa limite${cible}"
        fi
    done <<< "$resultat"
done <<< "$bases"

perfdata="'pire_sequence'=${pire}%;${seuil_warning};${seuil_critical};0;100 'sequences'=${nb_sequences};;;0 'non_lisibles'=${illisibles};;;0"
prefixe="PostgreSQL ${hote}:${port}"
texte_ok="${nb_sequences} séquence(s), la plus avancée ${pire_nom} à ${pire} % de sa limite"
(( illisibles > 0 )) && texte_ok+=", ${illisibles} non lisible(s) faute de droit"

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
