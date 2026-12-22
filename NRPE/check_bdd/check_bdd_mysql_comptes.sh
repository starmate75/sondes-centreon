#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_comptes.sh
# Description : Audite les comptes d'un serveur MySQL/MariaDB : comptes sans
#               mot de passe, comptes anonymes, root ou SUPER joignables de
#               n'importe quelle adresse, mots de passe expirés, et base de
#               test laissée par l'installation
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mysql_comptes.sh <hote> [-p <port>] [-C <credentials>]
#               [-x <compte@hote,...>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Contrôles :
#   - compte sans mot de passe (hors authentification par socket
#     unix_socket / auth_socket, qui n'en a pas besoin)       → CRITICAL
#   - compte anonyme (utilisateur vide)                        → CRITICAL
#   - root, ou compte doté de SUPER, ouvert à '%'              → WARNING
#   - compte au mot de passe expiré (connexion bloquée au
#     prochain renouvellement de session applicative)          → WARNING
#   - base « test » présente (accessible à tous sur les
#     anciennes installations)                                 → WARNING
# -x exclut des comptes connus et assumés (format compte@hote, séparés par
# des virgules), par exemple un compte de réplication restreint par pare-feu.
# Les comptes verrouillés (ACCOUNT LOCK) sont ignorés : ils ne peuvent pas
# se connecter.
#
# Droit requis : SELECT sur mysql.user (MariaDB : la vue mysql.user suffit).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mysql_credentials.cnf, au
# format my.cnf ; absent = ~/.my.cnf du compte, ou socket avec unix_socket) :
#   [client]
#   user=supervision
#   password=...
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Audit complet :
#   ./check_bdd_mysql_comptes.sh /var/run/mysqld/mysqld.sock
#
#   Compte de réplication ouvert volontairement :
#   ./check_bdd_mysql_comptes.sh 10.32.72.41 -x 'replication@%'
#
#   --- Commande Centreon (exécution depuis le poller, une fois par jour) ---
#   $USER1$/check_bdd_mysql_comptes.sh $HOSTADDRESS$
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
exclusions=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 3306)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/mysql_credentials.cnf)
  -x  Comptes exclus, format compte@hote séparés par des virgules
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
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

# Une ligne par compte actif : compte@hote, sans mot de passe, SUPER,
# expiré. MariaDB 10.4 et plus rangent le verrouillage dans le JSON de
# mysql.global_priv, que la vue mysql.user n'expose pas.
if [[ "$moteur" == "MariaDB" ]]; then
    sql="SELECT CONCAT(u.User, '@', u.Host),
                (u.authentication_string = '' AND u.plugin NOT IN ('unix_socket', 'auth_socket')),
                u.Super_priv = 'Y', u.password_expired = 'Y'
           FROM mysql.user u JOIN mysql.global_priv g ON g.User = u.User AND g.Host = u.Host
          WHERE IFNULL(JSON_EXTRACT(g.Priv, '$.account_locked'), 'false') <> 'true' AND u.is_role = 'N'"
else
    sql="SELECT CONCAT(User, '@', Host),
                (authentication_string = '' AND plugin NOT IN ('unix_socket', 'auth_socket')),
                Super_priv = 'Y', password_expired = 'Y'
           FROM mysql.user
          WHERE account_locked = 'N'"
fi
resultat=$(requete "$sql") || echec_connexion "$resultat"
base_test=$(requete "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = 'test'") || base_test=0

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

# Vrai si le compte figure dans la liste -x
exclu() {
    [[ ",${exclusions}," == *",$1,"* ]]
}

nb=0
sans_mdp_n=0
while IFS=$'\t' read -r compte sans_mdp super expire; do
    [[ -z "$compte" ]] && continue
    nb=$((nb + 1))
    exclu "$compte" && continue
    utilisateur=${compte%@*}
    origine=${compte##*@}
    if [[ -z "$utilisateur" ]]; then
        signaler $CRITICAL "compte anonyme @${origine}"
        continue
    fi
    if [[ "$sans_mdp" == "1" ]]; then
        sans_mdp_n=$((sans_mdp_n + 1))
        signaler $CRITICAL "${compte} sans mot de passe"
    fi
    if [[ "$origine" == "%" ]]; then
        [[ "$utilisateur" == "root" ]] && signaler $WARNING "root joignable de n'importe quelle adresse (root@%)"
        [[ "$utilisateur" != "root" && "$super" == "1" ]] && signaler $WARNING "${compte} doté de SUPER et joignable de n'importe quelle adresse"
    fi
    [[ "$expire" == "1" ]] && signaler $WARNING "${compte} : mot de passe expiré"
done <<< "$resultat"
[[ "$base_test" == "1" ]] && signaler $WARNING "base « test » présente"

perfdata="'comptes'=${nb};;;0 'sans_mot_de_passe'=${sans_mdp_n};;0;0 'anomalies'=${#problemes[@]};;;0"
prefixe="${moteur} ${hote}${port_affiche}"
texte_ok="${nb} compte(s) actif(s), aucun sans mot de passe, ni anonyme, ni d'administration ouvert à tous"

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
