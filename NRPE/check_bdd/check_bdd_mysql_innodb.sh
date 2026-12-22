#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mysql_innodb.sh
# Description : Surveille le moteur InnoDB de MySQL/MariaDB : longueur de la
#               liste d'historique (purge en retard), taux de succès du
#               buffer pool, interblocages, attentes de verrous de ligne et
#               attentes de pages libres, mesurés entre deux contrôles
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_mysql_innodb.sh <hote> [-p <port>] [-C <credentials>]
#               [-w <longueur>] [-c <longueur>] [-b <%>] [-B <%>]
#               [-x <interblocages>] [-X <interblocages>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La liste d'historique (History list length) compte les versions anciennes
# de lignes qu'InnoDB garde pour les transactions en cours et que le thread
# de purge n'a pas encore supprimées. Elle reste de quelques milliers en
# régime normal. Une transaction ouverte des heures (souvent une connexion
# applicative en autocommit=0 oubliée, ou un mysqldump sans
# --single-transaction interrompu) la fait grimper sans fin : l'undo
# tablespace gonfle, chaque lecture doit remonter des chaînes de versions de
# plus en plus longues et le serveur ralentit sur toutes les tables.
#
# Contrôles :
#   - liste d'historique ≥ -w / -c          (défaut 1 000 000 / 5 000 000)
#   - succès du buffer pool < -b / -B %     (défaut 95 / 90), sur l'intervalle,
#     ignoré sous 10 000 lectures logiques
#   - interblocages sur l'intervalle ≥ -x / -X (défaut 1 / 10)
#   - attentes de page libre (Innodb_buffer_pool_wait_free) → WARNING :
#     le buffer pool ne vide plus ses pages assez vite
# Les compteurs cumulés sont comparés au relevé précédent (fichier d'état) ;
# le premier passage ne juge que la liste d'historique.
#
# Droit requis : PROCESS (SHOW ENGINE INNODB STATUS).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mysql_credentials.cnf, au
# format my.cnf ; absent = ~/.my.cnf du compte, ou socket avec unix_socket) :
#   [client]
#   user=supervision
#   password=...
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur local par le socket :
#   ./check_bdd_mysql_innodb.sh /var/run/mysqld/mysqld.sock
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mysql_innodb.sh $HOSTADDRESS$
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
seuil_warning=1000000
seuil_critical=5000000
cache_warning=95
cache_critical=90
interblocages_warning=1
interblocages_critical=10
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 3306)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/mysql_credentials.cnf)
  -w  Longueur de la liste d'historique avant WARNING (défaut 1000000)
  -c  Longueur de la liste d'historique avant CRITICAL (défaut 5000000)
  -b  Succès du buffer pool sous lequel passer en WARNING, en % (défaut 95)
  -B  Succès du buffer pool sous lequel passer en CRITICAL, en % (défaut 90)
  -x  Interblocages sur l'intervalle avant WARNING (défaut 1)
  -X  Interblocages sur l'intervalle avant CRITICAL (défaut 10)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:b:B:x:X:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        b) cache_warning="$OPTARG" ;;
        B) cache_critical="$OPTARG" ;;
        x) interblocages_warning="$OPTARG" ;;
        X) interblocages_critical="$OPTARG" ;;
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

# Lit le relevé précédent (« horodatage valeur… ») puis enregistre le relevé
# courant ; les compteurs PostgreSQL sont cumulés depuis le démarrage ou la
# dernière remise à zéro, seul l'écart entre deux contrôles a un sens
lire_et_enregistrer_etat() {
    etat_precedent=""
    [[ -r "$fichier_etat" ]] && etat_precedent=$(head -1 "$fichier_etat")
    printf '%s\n' "$1" > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}

statut_innodb=$(requete "SHOW ENGINE INNODB STATUS") || echec_connexion "$statut_innodb"
historique=$(grep -o 'History list length [0-9]*' <<< "$statut_innodb" | grep -o '[0-9]*$' | head -1)
[[ -z "$historique" ]] && { echo "UNKNOWN - ${moteur} ${hote}${port_affiche} : longueur de la liste d'historique absente de SHOW ENGINE INNODB STATUS"; exit $UNKNOWN; }

statut=$(requete "SHOW GLOBAL STATUS WHERE Variable_name IN ('Innodb_buffer_pool_read_requests','Innodb_buffer_pool_reads','Innodb_row_lock_waits','Innodb_buffer_pool_wait_free','Innodb_deadlocks','Uptime')") || echec_connexion "$statut"
valeur() { awk -v n="$1" '$1 == n { print $2 }' <<< "$statut"; }
lectures_logiques=$(valeur Innodb_buffer_pool_read_requests)
lectures_disque=$(valeur Innodb_buffer_pool_reads)
attentes_verrou=$(valeur Innodb_row_lock_waits)
attentes_page=$(valeur Innodb_buffer_pool_wait_free)
interblocages=$(valeur Innodb_deadlocks)
# MySQL n'a pas Innodb_deadlocks : compteur lock_deadlocks d'INNODB_METRICS,
# actif par défaut
if [[ -z "$interblocages" ]]; then
    interblocages=$(requete "SELECT COUNT FROM information_schema.INNODB_METRICS WHERE NAME = 'lock_deadlocks'") || interblocages=""
    [[ "$interblocages" =~ ^[0-9]+$ ]] || interblocages=0
fi

nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_mysql_innodb_$(id -u)_${nom_hote%_}_${port}.etat"
lire_et_enregistrer_etat "$(date +%s) ${lectures_logiques} ${lectures_disque} ${interblocages} ${attentes_verrou} ${attentes_page}"
read -r t0 logiques0 disque0 interblocages0 verrou0 page0 <<< "$etat_precedent"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

if (( historique >= seuil_critical )); then
    signaler $CRITICAL "liste d'historique à ${historique} (purge bloquée par une transaction ancienne ?)"
elif (( historique >= seuil_warning )); then
    signaler $WARNING "liste d'historique à ${historique} (purge en retard)"
fi

perfdata="'historique'=${historique};${seuil_warning};${seuil_critical};0"
texte_ok="liste d'historique ${historique}"
if [[ -n "${page0:-}" ]] && (( lectures_logiques >= logiques0 )); then
    duree=$(( $(date +%s) - t0 ))
    d_logiques=$((lectures_logiques - logiques0)); d_disque=$((lectures_disque - disque0))
    d_interblocages=$((interblocages - interblocages0)); d_verrou=$((attentes_verrou - verrou0)); d_page=$((attentes_page - page0))
    taux=$(LC_ALL=C awk -v l="$d_logiques" -v d="$d_disque" 'BEGIN { if (l > 0) printf "%.2f", (l - d) * 100 / l; else print "100.00" }')
    if (( d_logiques >= 10000 )); then
        if LC_ALL=C awk -v v="$taux" -v s="$cache_critical" 'BEGIN { exit !(v < s) }'; then
            signaler $CRITICAL "succès du buffer pool ${taux} % (${d_disque} pages lues sur disque)"
        elif LC_ALL=C awk -v v="$taux" -v s="$cache_warning" 'BEGIN { exit !(v < s) }'; then
            signaler $WARNING "succès du buffer pool ${taux} % (${d_disque} pages lues sur disque)"
        fi
    fi
    if (( d_interblocages >= interblocages_critical )); then
        signaler $CRITICAL "${d_interblocages} interblocage(s) depuis le contrôle précédent"
    elif (( d_interblocages >= interblocages_warning )); then
        signaler $WARNING "${d_interblocages} interblocage(s) depuis le contrôle précédent"
    fi
    (( d_page > 0 )) && signaler $WARNING "${d_page} attente(s) de page libre dans le buffer pool"
    perfdata+=" 'buffer_pool'=${taux}%;${cache_warning}:;${cache_critical}:;0;100 'interblocages'=${d_interblocages};${interblocages_warning};${interblocages_critical};0 'attentes_verrou'=${d_verrou};;;0"
    texte_ok+=", sur $((duree / 60)) min : buffer pool ${taux} %, ${d_interblocages} interblocage(s), ${d_verrou} attente(s) de verrou"
else
    texte_ok+=" (référence des compteurs enregistrée)"
fi
prefixe="${moteur} ${hote}${port_affiche}"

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
