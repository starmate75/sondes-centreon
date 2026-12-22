#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_tables_sans_cle.sh
# Description : Recense les tables MySQL/MariaDB sans clé primaire et les
#               tables non transactionnelles (MyISAM, Aria, MEMORY), deux
#               défauts qui cassent ou ralentissent la réplication, et que
#               Galera et Group Replication ne tolèrent pas
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mysql_tables_sans_cle.sh <hote> [-p <port>]
#               [-C <credentials>] [-b <base>] [-x <base.table,...>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Avec la réplication en format ROW, chaque UPDATE ou DELETE sur une table
# sans clé primaire oblige le réplica à parcourir toute la table pour chaque
# ligne modifiée : un DELETE de 10 000 lignes sur une table de 1 million de
# lignes, c'est 10 milliards de lignes lues, et un retard de réplication de
# plusieurs heures. Group Replication refuse toute écriture sur ces tables ;
# Galera les réplique mal et peut désynchroniser les nœuds.
# Les tables MyISAM ou Aria ne sont pas répliquées par Galera, et ne
# supportent ni transaction ni reprise sur incident (réparation après chaque
# arrêt brutal).
#
# Niveau : WARNING sur un serveur seul ou en réplication classique,
# CRITICAL dès que Galera (wsrep_on) ou Group Replication est actif, où ces
# tables ont un impact direct sur le cluster. Les bases système sont
# exclues ; -x exclut des tables connues (séparées par des virgules).
# Une clé UNIQUE sur des colonnes NOT NULL vaut clé primaire pour InnoDB et
# n'est pas signalée.
#
# Droit requis : SELECT sur les bases contrôlées.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mysql_credentials.cnf, au
# format my.cnf ; absent = ~/.my.cnf du compte, ou socket avec unix_socket) :
#   [client]
#   user=supervision
#   password=...
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les bases :
#   ./check_bdd_mysql_tables_sans_cle.sh 10.32.72.41
#
#   Table de journal en MyISAM assumée :
#   ./check_bdd_mysql_tables_sans_cle.sh 10.32.72.41 -x appli.journal
#
#   --- Commande Centreon (exécution depuis le poller, une fois par jour) ---
#   $USER1$/check_bdd_mysql_tables_sans_cle.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=3306
fichier_creds="/etc/centreon/mysql_credentials.cnf"
creds_explicite=0
base_unique=""
exclusions=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 3306)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/mysql_credentials.cnf)
  -b  Ne contrôler que cette base (défaut : toutes sauf les bases système)
  -x  Tables exclues, format base.table séparées par des virgules
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:b:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        b) base_unique="$OPTARG" ;;
        x) exclusions="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument : adresse, localhost ou chemin du socket)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }

client=""
for candidat in mariadb mysql; do
    command -v "$candidat" >/dev/null 2>&1 && { client="$candidat"; break; }
done
[[ -z "$client" ]] && { echo "UNKNOWN - Aucun client mariadb/mysql trouvé"; exit $UNKNOWN; }

# --defaults-file doit précéder toute autre option du client
arguments=()
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    arguments+=("--defaults-file=${fichier_creds}")
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
arguments+=(-N -B --connect-timeout="$delai")
if [[ "$hote" == /* ]]; then
    arguments+=(-S "$hote")
else
    arguments+=(-h "$hote" -P "$port")
fi

# Exécute une requête ; sortie brute, une ligne par enregistrement, colonnes
# séparées par une tabulation (les champs vides sont rendus « NULL » ou ""
# selon la requête : chaque sonde n'en lit jamais deux vides d'affilée)
requete() {
    timeout -k 2 $((delai + 5)) "$client" "${arguments[@]}" -e "$1" 2>&1
}

# Sort en CRITICAL avec la première ligne d'erreur du client
echec_connexion() {
    [[ -z "$1" ]] && set -- "aucune réponse dans le délai imparti"
    echo "CRITICAL - ${moteur:-${libelle_moteur:-MySQL}} ${hote}${port_affiche} : $( (grep -m1 '^ERROR' <<< "$1" || head -1 <<< "$1") | sed -E 's/^(mysql|mariadb|ERROR [0-9]+ \([0-9A-Z]+\)): ?//; s/^ERROR [0-9]+ \([0-9A-Z]+\)( at line [0-9]+)?: //' | cut -c1-150)"
    exit $CRITICAL
}

port_affiche=":${port}"
[[ "$hote" == /* ]] && port_affiche=""
version_texte=$(requete "SELECT VERSION()") || echec_connexion "$version_texte"
[[ "$version_texte" =~ ^[0-9]+\. ]] || { echo "UNKNOWN - ${hote}${port_affiche} : réponse inattendue à SELECT VERSION()"; exit $UNKNOWN; }
moteur="MySQL"
[[ "$version_texte" == *MariaDB* ]] && moteur="MariaDB"

filtre="t.TABLE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')"
[[ -n "$base_unique" ]] && filtre="t.TABLE_SCHEMA = '${base_unique//\'/\'\'}'"

# Clé primaire ou index unique dont aucune colonne n'accepte NULL
sql="SELECT CONCAT(t.TABLE_SCHEMA, '.', t.TABLE_NAME), IFNULL(t.ENGINE, '?'),
            EXISTS (SELECT 1 FROM information_schema.STATISTICS s
                     WHERE s.TABLE_SCHEMA = t.TABLE_SCHEMA AND s.TABLE_NAME = t.TABLE_NAME AND s.NON_UNIQUE = 0
                     GROUP BY s.INDEX_NAME HAVING SUM(s.NULLABLE = 'YES') = 0)
       FROM information_schema.TABLES t
      WHERE t.TABLE_TYPE = 'BASE TABLE' AND ${filtre}"
resultat=$(requete "$sql") || echec_connexion "$resultat"

cluster=$(requete "SELECT IF(@@wsrep_on, 'Galera', '')" 2>/dev/null)
[[ "$cluster" != "Galera" ]] && cluster=""
if [[ -z "$cluster" ]]; then
    gr=$(requete "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE = 'ONLINE'" 2>/dev/null)
    [[ "$gr" =~ ^[1-9] ]] && cluster="Group Replication"
fi
niveau=$WARNING
[[ -n "$cluster" ]] && niveau=$CRITICAL

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb_tables=0
sans_cle=()
non_transactionnelles=()
while IFS=$'\t' read -r table moteur_table a_une_cle; do
    [[ -z "$table" ]] && continue
    nb_tables=$((nb_tables + 1))
    [[ ",${exclusions}," == *",${table},"* ]] && continue
    [[ "$a_une_cle" != "1" ]] && sans_cle+=("$table")
    case $moteur_table in
        InnoDB|ROCKSDB|NDBCLUSTER|ndbcluster|SEQUENCE) ;;
        *) non_transactionnelles+=("${table} (${moteur_table})") ;;
    esac
done <<< "$resultat"

suffixe=""
[[ -n "$cluster" ]] && suffixe=" (${cluster} actif)"
# Liste tronquée : une base héritée peut en compter des centaines
lister() {
    local -a elements=("$@")
    local texte
    texte=$(printf '%s, ' "${elements[@]:0:8}")
    texte=${texte%, }
    (( ${#elements[@]} > 8 )) && texte+=" et $(( ${#elements[@]} - 8 )) autre(s)"
    printf '%s' "$texte"
}
(( ${#sans_cle[@]} > 0 )) && signaler $niveau "${#sans_cle[@]} table(s) sans clé primaire${suffixe} : $(lister "${sans_cle[@]}")"
(( ${#non_transactionnelles[@]} > 0 )) && signaler $niveau "${#non_transactionnelles[@]} table(s) non transactionnelle(s)${suffixe} : $(lister "${non_transactionnelles[@]}")"

perfdata="'tables'=${nb_tables};;;0 'sans_cle'=${#sans_cle[@]};0;;0 'non_transactionnelles'=${#non_transactionnelles[@]};0;;0"
prefixe="${moteur} ${hote}${port_affiche}"
texte_ok="${nb_tables} table(s), toutes en InnoDB avec une clé primaire${suffixe}"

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
