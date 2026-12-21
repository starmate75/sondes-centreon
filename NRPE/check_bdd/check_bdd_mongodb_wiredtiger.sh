#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_mongodb_wiredtiger.sh
# Description : Surveille le moteur WiredTiger d'un serveur MongoDB : remplissage
#               du cache et part de pages modifiées par rapport aux seuils
#               d'éviction, évictions faites par les threads applicatifs, et
#               files d'attente d'exécution (tickets de lecture et d'écriture)
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_mongodb_wiredtiger.sh <hote> [-p <port>]
#               [-C <credentials>] [-w <%>] [-c <%>] [-W <%>] [-X <%>]
#               [-q <operations>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# WiredTiger évince en tâche de fond tant que le cache reste sous 80 % de
# remplissage et sous 5 % de pages modifiées (eviction_target et
# eviction_dirty_target). Au-delà de 95 % de remplissage ou de 20 % de pages
# modifiées (eviction_trigger, eviction_dirty_trigger), il réquisitionne
# les threads des requêtes pour évincer : chaque opération paie alors
# l'écriture de pages sur disque, et les latences s'envolent sans qu'aucune
# requête ne soit lente en elle-même. C'est le symptôme d'un cache trop
# petit ou d'un disque qui ne suit plus les écritures.
#
# Contrôles :
#   - cache rempli à ≥ -w / -c %             (défaut 90 / 95)
#   - pages modifiées ≥ -W / -X % du cache   (défaut 10 / 20)
#   - pages évincées par les threads applicatifs depuis le contrôle
#     précédent                              → WARNING
#   - opérations en attente d'un ticket ≥ -q (défaut 10) → WARNING ;
#     aucun ticket libre                     → CRITICAL
# Les files d'exécution sont lues dans queues.execution (MongoDB 7 et plus)
# ou wiredTiger.concurrentTransactions (versions antérieures).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/mongodb_credentials.conf ;
# absent = connexion sans authentification) :
#   MONGO_USER="supervision"
#   MONGO_PASS="..."
#   MONGO_AUTHDB="admin"
#   MONGO_OPTIONS="tls=true&tlsAllowInvalidCertificates=true"   (facultatif)
# Rôle requis : clusterMonitor. Le mot de passe passe par l'environnement de
# mongosh, jamais par sa ligne de commande.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur local :
#   ./check_bdd_mongodb_wiredtiger.sh 127.0.0.1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_mongodb_wiredtiger.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=27017
fichier_creds="/etc/centreon/mongodb_credentials.conf"
creds_explicite=0
cache_warning=90
cache_critical=95
sale_warning=10
sale_critical=20
file_max=10
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur MongoDB (premier argument)
  -p  Port (défaut 27017)
  -C  Fichier d'identifiants MONGO_USER / MONGO_PASS (défaut /etc/centreon/mongodb_credentials.conf)
  -w  Remplissage du cache avant WARNING, en % (défaut 90)
  -c  Remplissage du cache avant CRITICAL, en % (défaut 95)
  -W  Pages modifiées avant WARNING, en % du cache (défaut 10)
  -X  Pages modifiées avant CRITICAL, en % du cache (défaut 20)
  -q  Opérations en attente d'un ticket avant WARNING (défaut 10)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:W:X:q:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) cache_warning="$OPTARG" ;;
        c) cache_critical="$OPTARG" ;;
        W) sale_warning="$OPTARG" ;;
        X) sale_critical="$OPTARG" ;;
        q) file_max="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }
command -v mongosh >/dev/null 2>&1 || { echo "UNKNOWN - mongosh introuvable"; exit $UNKNOWN; }
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

prefixe="MongoDB ${hote}:${port}"
export SUPERVISION_HOTE="$hote" SUPERVISION_PORT="$port" SUPERVISION_DELAI="$delai"
export SUPERVISION_USER="${MONGO_USER:-}" SUPERVISION_PASS="${MONGO_PASS:-}" SUPERVISION_AUTHDB="${MONGO_AUTHDB:-admin}" SUPERVISION_OPTIONS="${MONGO_OPTIONS:-}"

# Le script mongosh construit l'URI à partir de l'environnement et rend une
# ligne de valeurs séparées par des espaces
script='
const e = process.env;
let uri = "mongodb://";
if (e.SUPERVISION_USER) uri += encodeURIComponent(e.SUPERVISION_USER) + ":" + encodeURIComponent(e.SUPERVISION_PASS) + "@";
uri += e.SUPERVISION_HOTE + ":" + e.SUPERVISION_PORT + "/?directConnection=true&serverSelectionTimeoutMS=" + (e.SUPERVISION_DELAI * 1000);
if (e.SUPERVISION_USER) uri += "&authSource=" + e.SUPERVISION_AUTHDB;
if (e.SUPERVISION_OPTIONS) uri += "&" + e.SUPERVISION_OPTIONS;
const s = connect(uri).adminCommand({ serverStatus: 1 });
const c = s.wiredTiger.cache;
const q = (s.queues && s.queues.execution) ? s.queues.execution : s.wiredTiger.concurrentTransactions;
print([s.version, c["maximum bytes configured"], c["bytes currently in the cache"], c["tracked dirty bytes in the cache"],
       c["pages evicted by application threads"] || 0,
       q.read.available, q.read.totalTickets, q.write.available, q.write.totalTickets,
       (s.globalLock.currentQueue.readers || 0) + (s.globalLock.currentQueue.writers || 0), s.uptime].join(" "));
'
sortie=$(timeout -k 2 $((delai + 10)) mongosh --nodb --quiet --eval "$script" 2>&1)
if (( $? != 0 )) || ! [[ "$(tail -1 <<< "$sortie")" =~ ^[0-9.]+[a-z0-9.-]*\ [0-9] ]]; then
    echo "CRITICAL - ${prefixe} : $(grep -m1 -E 'Error|error' <<< "$sortie" | sed -E 's/^.*(MongoServerSelectionError|MongoServerError|MongoNetworkError|Error): ?//' | cut -c1-150)"
    exit $CRITICAL
fi
read -r version maximum cache sale evictions_appli lecture_libres lecture_total ecriture_libres ecriture_total en_attente uptime <<< "$(tail -1 <<< "$sortie")"

# Lit le relevé précédent (« horodatage valeur… ») puis enregistre le relevé
# courant ; les compteurs PostgreSQL sont cumulés depuis le démarrage ou la
# dernière remise à zéro, seul l'écart entre deux contrôles a un sens
lire_et_enregistrer_etat() {
    etat_precedent=""
    [[ -r "$fichier_etat" ]] && etat_precedent=$(head -1 "$fichier_etat")
    printf '%s\n' "$1" > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}
nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_mongodb_wiredtiger_$(id -u)_${nom_hote%_}_${port}.etat"
lire_et_enregistrer_etat "${uptime} ${evictions_appli}"
read -r uptime0 evictions0 <<< "$etat_precedent"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

remplissage=$(LC_ALL=C awk -v c="$cache" -v m="$maximum" 'BEGIN { printf "%.1f", c * 100 / m }')
part_sale=$(LC_ALL=C awk -v d="$sale" -v m="$maximum" 'BEGIN { printf "%.1f", d * 100 / m }')
depasse() { LC_ALL=C awk -v v="$1" -v s="$2" 'BEGIN { exit !(v >= s) }'; }

if depasse "$remplissage" "$cache_critical"; then
    signaler $CRITICAL "cache WiredTiger plein à ${remplissage} % (les requêtes évincent elles-mêmes)"
elif depasse "$remplissage" "$cache_warning"; then
    signaler $WARNING "cache WiredTiger plein à ${remplissage} %"
fi
if depasse "$part_sale" "$sale_critical"; then
    signaler $CRITICAL "${part_sale} % du cache en pages modifiées (disque trop lent pour les écritures)"
elif depasse "$part_sale" "$sale_warning"; then
    signaler $WARNING "${part_sale} % du cache en pages modifiées"
fi
if [[ -n "${evictions0:-}" ]] && (( uptime >= uptime0 && evictions_appli > evictions0 )); then
    signaler $WARNING "$((evictions_appli - evictions0)) page(s) évincée(s) par les threads applicatifs depuis le contrôle précédent"
fi
if (( lecture_libres == 0 || ecriture_libres == 0 )); then
    signaler $CRITICAL "plus aucun ticket libre (lecture ${lecture_libres}/${lecture_total}, écriture ${ecriture_libres}/${ecriture_total})"
elif (( en_attente >= file_max )); then
    signaler $WARNING "${en_attente} opération(s) en attente d'exécution"
fi

perfdata="'cache'=${remplissage}%;${cache_warning};${cache_critical};0;100 'pages_modifiees'=${part_sale}%;${sale_warning};${sale_critical};0;100 'tickets_lecture'=${lecture_libres};;0:;0;${lecture_total} 'tickets_ecriture'=${ecriture_libres};;0:;0;${ecriture_total} 'en_attente'=${en_attente};${file_max};;0"
texte_ok="version ${version}, cache $((maximum / 1048576)) Mo rempli à ${remplissage} % (${part_sale} % modifié), tickets libres ${lecture_libres}/${lecture_total} en lecture et ${ecriture_libres}/${ecriture_total} en écriture"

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
