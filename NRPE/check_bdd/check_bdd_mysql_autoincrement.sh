#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_autoincrement.sh
# Description : Détecte les colonnes AUTO_INCREMENT de MySQL/MariaDB proches de
#               la valeur maximale de leur type (tinyint à bigint, signé ou
#               non signé)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mysql_autoincrement.sh <hote> [-p <port>]
#               [-C <credentials>] [-b <base>] [-w <%>] [-c <%>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une clé primaire INT signée s'arrête à 2 147 483 647. Le jour où le
# compteur l'atteint, chaque INSERT échoue avec « Duplicate entry
# '2147483647' for key 'PRIMARY' » (ou « Failed to read auto-increment value
# from storage engine ») : l'application est à l'arrêt, et le passage en
# BIGINT réécrit toute la table. Les sauts de compteur (INSERT IGNORE, ON
# DUPLICATE KEY UPDATE, rollbacks, innodb_autoinc_lock_mode=2) consomment des
# valeurs bien plus vite que le nombre de lignes ne le laisse croire.
#
# La valeur suivante (information_schema.TABLES.AUTO_INCREMENT) est rapportée
# au maximum du type de la colonne. Défaut : WARNING à 75 %, CRITICAL à 90 %.
# Les bases système sont exclues. MySQL 8 met en cache ces statistiques
# (information_schema_stats_expiry, 24 h par défaut) : la sonde le désactive
# pour sa session.
#
# Droit requis : SELECT sur les bases contrôlées (information_schema ne
# montre que les tables visibles du compte).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mysql_credentials.cnf, au
# format my.cnf ; absent = ~/.my.cnf du compte, ou socket avec unix_socket) :
#   [client]
#   user=supervision
#   password=...
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Toutes les bases, une fois par jour :
#   ./check_bdd_mysql_autoincrement.sh 10.32.72.41
#
#   Une seule base :
#   ./check_bdd_mysql_autoincrement.sh /var/run/mysqld/mysqld.sock -b appli
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mysql_autoincrement.sh $HOSTADDRESS$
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
seuil_warning=75
seuil_critical=90
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 3306)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/mysql_credentials.cnf)
  -b  Ne contrôler que cette base (défaut : toutes sauf les bases système)
  -w  Consommation avant WARNING, en % du maximum du type (défaut 75)
  -c  Consommation avant CRITICAL, en % du maximum du type (défaut 90)
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:b:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        b) base_unique="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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
preambule=""
[[ "$moteur" == "MySQL" ]] && preambule="SET SESSION information_schema_stats_expiry = 0;"

sql="${preambule}
SELECT CONCAT(t.TABLE_SCHEMA, '.', t.TABLE_NAME, '.', c.COLUMN_NAME), c.COLUMN_TYPE,
       ROUND(100 * (t.AUTO_INCREMENT - 1) /
         (CASE c.DATA_TYPE WHEN 'tinyint' THEN 255 WHEN 'smallint' THEN 65535 WHEN 'mediumint' THEN 16777215
                           WHEN 'int' THEN 4294967295 ELSE 18446744073709551615 END
          / IF(c.COLUMN_TYPE LIKE '%unsigned%', 1, 2)), 2)
  FROM information_schema.TABLES t
  JOIN information_schema.COLUMNS c ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME AND c.EXTRA LIKE '%auto_increment%'
 WHERE ${filtre} AND t.AUTO_INCREMENT IS NOT NULL
 ORDER BY 3 DESC"
resultat=$(requete "$sql") || echec_connexion "$resultat"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb=0
pire="0.00"
pire_nom="aucune"
while IFS=$'\t' read -r colonne type pct; do
    [[ -z "$colonne" ]] && continue
    nb=$((nb + 1))
    (( nb == 1 )) && { pire=$pct; pire_nom=$colonne; }
    entier=${pct%.*}
    if (( entier >= seuil_critical )); then
        signaler $CRITICAL "${colonne} (${type}) à ${pct} % de son maximum"
    elif (( entier >= seuil_warning )); then
        signaler $WARNING "${colonne} (${type}) à ${pct} % de son maximum"
    fi
done <<< "$resultat"

perfdata="'pire_colonne'=${pire}%;${seuil_warning};${seuil_critical};0;100 'colonnes'=${nb};;;0"
prefixe="${moteur} ${hote}${port_affiche}"
texte_ok="${nb} colonne(s) AUTO_INCREMENT, la plus avancée ${pire_nom} à ${pire} %"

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
