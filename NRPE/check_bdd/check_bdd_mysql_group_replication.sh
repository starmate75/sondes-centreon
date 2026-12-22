#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_group_replication.sh
# Description : Supervise un membre de MySQL Group Replication (InnoDB
#               Cluster) : état du membre local, membres en ligne du groupe,
#               présence d'un primaire, files de certification et
#               d'application, et membres attendus
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mysql_group_replication.sh <hote> [-p <port>]
#               [-C <credentials>] [-n <membres>] [-w <transactions>]
#               [-c <transactions>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Group Replication exige une majorité de membres ONLINE pour accepter des
# écritures. Un membre isolé passe en ERROR ou est expulsé, puis tente de
# rejoindre le groupe en RECOVERING. Sans majorité (deux membres sur trois
# UNREACHABLE), le groupe se bloque entièrement, écritures comprises, jusqu'à
# une intervention manuelle (group_replication_force_members).
#
# Contrôles, vus depuis le membre interrogé :
#   - membre local hors ligne (OFFLINE, ERROR)        → CRITICAL
#   - membres ONLINE < majorité du groupe              → CRITICAL (quorum perdu)
#   - membre UNREACHABLE ou ERROR                      → CRITICAL
#   - membre RECOVERING                                → WARNING
#   - aucun PRIMARY en mode primaire unique            → CRITICAL
#   - moins de membres que -n                          → CRITICAL (défaut 0 = pas de contrôle)
#   - transactions en attente de certification ou
#     d'application sur un membre ≥ -w / -c            → WARNING / CRITICAL (défaut 100 / 1000)
#     (au-delà, le contrôle de flux ralentit tout le groupe)
# Group Replication absent ou jamais démarré → UNKNOWN.
#
# Droit requis : SELECT sur performance_schema.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mysql_credentials.cnf, au
# format my.cnf ; absent = ~/.my.cnf du compte, ou socket avec unix_socket) :
#   [client]
#   user=supervision
#   password=...
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Cluster de trois membres :
#   ./check_bdd_mysql_group_replication.sh 10.32.72.42 -n 3
#
#   --- Commande Centreon (exécution depuis le poller, un service par membre) ---
#   $USER1$/check_bdd_mysql_group_replication.sh $HOSTADDRESS$ -n 3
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
membres_attendus=0
seuil_warning=100
seuil_critical=1000
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du membre, localhost, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 3306)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/mysql_credentials.cnf)
  -n  Nombre de membres attendus (défaut : pas de contrôle)
  -w  Transactions en file sur un membre avant WARNING (défaut 100)
  -c  Transactions en file sur un membre avant CRITICAL (défaut 1000)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:n:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        n) membres_attendus="$OPTARG" ;;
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

prefixe="${moteur} ${hote}${port_affiche}"
mode=$(requete "SELECT @@group_replication_single_primary_mode, @@server_uuid") 2>/dev/null
if [[ $? -ne 0 || "$mode" == *"Unknown system variable"* ]]; then
    echo "UNKNOWN - ${prefixe} : Group Replication non installé sur ce serveur"
    exit $UNKNOWN
fi
read -r primaire_unique uuid_local <<< "$mode"

sql="SELECT m.MEMBER_ID, CONCAT(m.MEMBER_HOST, ':', m.MEMBER_PORT), m.MEMBER_STATE, IFNULL(m.MEMBER_ROLE, ''),
            IFNULL(s.COUNT_TRANSACTIONS_IN_QUEUE, 0), IFNULL(s.COUNT_TRANSACTIONS_REMOTE_IN_APPLIER_QUEUE, 0)
       FROM performance_schema.replication_group_members m
       LEFT JOIN performance_schema.replication_group_member_stats s ON s.MEMBER_ID = m.MEMBER_ID
      WHERE m.CHANNEL_NAME = 'group_replication_applier' AND m.MEMBER_ID <> ''"
resultat=$(requete "$sql") || echec_connexion "$resultat"
[[ -z "$resultat" ]] && { echo "UNKNOWN - ${prefixe} : Group Replication jamais démarré sur ce membre"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb=0
en_ligne=0
primaires=()
file_max=0
etat_local=""
while IFS=$'\t' read -r id membre etat_membre role certification application; do
    [[ -z "$id" ]] && continue
    nb=$((nb + 1))
    [[ "$id" == "$uuid_local" ]] && etat_local=$etat_membre
    case $etat_membre in
        ONLINE) en_ligne=$((en_ligne + 1)) ;;
        RECOVERING) signaler $WARNING "${membre} en cours de récupération (RECOVERING)" ;;
        OFFLINE) [[ "$id" != "$uuid_local" ]] && signaler $CRITICAL "${membre} hors ligne" ;;
        *) signaler $CRITICAL "${membre} ${etat_membre}" ;;
    esac
    [[ "$role" == "PRIMARY" && "$etat_membre" == "ONLINE" ]] && primaires+=("$membre")
    file=$(( certification > application ? certification : application ))
    (( file > file_max )) && file_max=$file
    if (( file >= seuil_critical )); then
        signaler $CRITICAL "${membre} : ${certification} transaction(s) à certifier, ${application} à appliquer"
    elif (( file >= seuil_warning )); then
        signaler $WARNING "${membre} : ${certification} transaction(s) à certifier, ${application} à appliquer"
    fi
done <<< "$resultat"

case $etat_local in
    ONLINE|RECOVERING) ;;
    *) signaler $CRITICAL "membre local ${etat_local:-absent du groupe} (ne participe plus à la réplication)" ;;
esac
if [[ "$etat_local" == "ONLINE" ]]; then
    (( en_ligne * 2 <= nb )) && signaler $CRITICAL "quorum perdu : ${en_ligne} membre(s) en ligne sur ${nb}, écritures bloquées"
    [[ "$primaire_unique" == "1" ]] && (( ${#primaires[@]} == 0 )) && signaler $CRITICAL "aucun membre PRIMARY"
fi
(( membres_attendus > 0 && nb < membres_attendus )) && signaler $CRITICAL "${nb} membre(s) dans le groupe sur ${membres_attendus} attendus"

perfdata="'en_ligne'=${en_ligne};;${membres_attendus}:;0;${nb} 'file_max'=${file_max};${seuil_warning};${seuil_critical};0"
texte_ok="${en_ligne}/${nb} membre(s) en ligne"
[[ "$primaire_unique" == "1" ]] && texte_ok+=", primaire ${primaires[0]:-?}"
[[ "$primaire_unique" != "1" ]] && texte_ok+=", mode multi-primaire"
texte_ok+=", file maximale ${file_max}"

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
