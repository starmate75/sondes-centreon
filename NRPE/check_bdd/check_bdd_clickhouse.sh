#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_clickhouse.sh
# Description : Supervise un serveur ClickHouse par son interface HTTP :
#               disponibilité, nombre de parts actives par partition (avant
#               « Too many parts »), tables répliquées en lecture seule ou en
#               retard, mutations bloquées et file d'envoi des tables
#               Distributed
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_clickhouse.sh <ip> [-p <port>] [-S] [-k]
#               [-C <credentials>] [-w <parts>] [-c <parts>] [-r <s>] [-R <s>]
#               [-m <minutes>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Chaque INSERT crée une « part » sur disque, que ClickHouse fusionne ensuite
# en tâche de fond. Si les insertions sont trop petites et trop fréquentes,
# ou si les fusions n'avancent plus (disque saturé, mutation lourde), le
# nombre de parts d'une partition grimpe : au-delà de parts_to_delay_insert
# (1000 par défaut) les INSERT sont ralentis, au-delà de
# parts_to_throw_insert (3000) ils échouent avec « Too many parts ».
#
# Contrôles :
#   - serveur injoignable ou /ping en échec            → CRITICAL
#   - parts actives d'une partition ≥ -w / -c          (défaut 300 / 1000)
#   - table répliquée en lecture seule (Keeper perdu)  → CRITICAL
#   - retard absolu d'un réplica ≥ -r / -R s           (défaut 300 / 1800)
#   - mutation non terminée depuis ≥ -m min avec une
#     erreur (latest_fail_reason)                      → WARNING (défaut 30)
#   - envois Distributed en erreur ou en file          → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/clickhouse_credentials.conf ;
# absent = utilisateur default sans mot de passe) :
#   CLICKHOUSE_USER="supervision"
#   CLICKHOUSE_PASSWORD="..."
# Droits : SELECT sur system.* (GRANT SELECT ON system.* TO supervision).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur local :
#   ./check_bdd_clickhouse.sh 127.0.0.1
#
#   HTTPS (port 8443) avec certificat interne :
#   ./check_bdd_clickhouse.sh 10.32.72.165 -p 8443 -S -k
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_clickhouse.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=8123
https=0
insecure=0
fichier_creds="/etc/centreon/clickhouse_credentials.conf"
creds_explicite=0
parts_warning=300
parts_critical=1000
retard_warning=300
retard_critical=1800
mutation_minutes=30
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur ClickHouse (premier argument)
  -p  Port HTTP (défaut 8123)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -C  Fichier d'identifiants CLICKHOUSE_USER / CLICKHOUSE_PASSWORD (défaut /etc/centreon/clickhouse_credentials.conf)
  -w  Parts actives d'une partition avant WARNING (défaut 300)
  -c  Parts actives d'une partition avant CRITICAL (défaut 1000)
  -r  Retard d'un réplica avant WARNING, en secondes (défaut 300)
  -R  Retard d'un réplica avant CRITICAL, en secondes (défaut 1800)
  -m  Âge d'une mutation en erreur avant WARNING, en minutes (défaut 30)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:SkC:w:c:r:R:m:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) parts_warning="$OPTARG" ;;
        c) parts_critical="$OPTARG" ;;
        r) retard_warning="$OPTARG" ;;
        R) retard_critical="$OPTARG" ;;
        m) mutation_minutes="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

# Écrit les en-têtes d'authentification ClickHouse dans la configuration curl
identifiants_curl() {
    {
        printf 'header = "X-ClickHouse-User: %s"\n' "${CLICKHOUSE_USER:-default}"
        [[ -n "${CLICKHOUSE_PASSWORD:-}" ]] && printf 'header = "X-ClickHouse-Key: %s"\n' "${CLICKHOUSE_PASSWORD//\"/\\\"}"
    } > "$config_curl"
}

prefixe="ClickHouse ${hote}:${port}"
[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
chmod 600 "$config_curl"
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
# Identifiants et jeton passent par le fichier de configuration curl :
# jamais dans la liste des processus
identifiants_curl

options_curl=(-s -S --max-time "$delai" --config "$config_curl" -w '\n%{http_code}')
(( insecure == 1 )) && options_curl+=(-k)
schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"

# Appelle une ressource et range le corps dans la variable nommée $2 ; code
# HTTP dans code_http. Appelée hors sous-shell pour que ses exit terminent
# la sonde. $3 : codes HTTP tolérés en plus de 200
appel() {
    local reponse code
    reponse=$(curl "${options_curl[@]}" "${@:4}" "${base_url}$1" 2>&1)
    code=$(tail -1 <<< "$reponse")
    reponse=$(sed '$d' <<< "$reponse")
    code_http=$code
    if [[ "$code" == "200" || " ${3:-} " == *" ${code} "* ]]; then
        printf -v "$2" '%s' "$reponse"
        return 0
    fi
    case $code in
        000) echo "CRITICAL - ${prefixe} : injoignable ($(head -1 <<< "$reponse" | sed 's/^curl: ([0-9]*) //' | cut -c1-120))"; exit $CRITICAL ;;
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code} sur $1), identifiants à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code} sur $1 ($(head -c 150 <<< "$reponse" | tr '\n' ' '))"; exit $CRITICAL ;;
    esac
}

# Exécute une requête SQL, résultat en TSV dans la variable nommée $2
sql() {
    appel "/?default_format=TSV" "$2" "" --data-binary "$1"
}

appel "/ping" pong
sql "SELECT version(), uptime()" infos
read -r version uptime <<< "$infos"
[[ "${uptime:-}" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${prefixe} : réponse inattendue à une requête SQL ($(head -c 100 <<< "$infos" | tr '\n|' ' /'))"; exit $UNKNOWN; }

sql "SELECT concat(database, '.', table, ' partition ', partition), count() FROM system.parts WHERE active GROUP BY database, table, partition ORDER BY 2 DESC LIMIT 1" parts
sql "SELECT concat(database, '.', table), is_readonly, is_session_expired, absolute_delay, queue_size FROM system.replicas" replicas
sql "SELECT concat(database, '.', table, ' ', mutation_id), dateDiff('minute', create_time, now()), replaceAll(substring(splitByString(': while ', latest_fail_reason)[1], 1, 120), '\n', ' ') FROM system.mutations WHERE NOT is_done AND latest_fail_reason != '' AND create_time < now() - INTERVAL ${mutation_minutes} MINUTE" mutations
sql "SELECT concat(database, '.', table), data_files, error_count, replaceAll(substring(last_exception, 1, 120), '\n', ' ') FROM system.distribution_queue WHERE error_count > 0 OR data_files > 100" envois

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

IFS=$'\t' read -r pire_partition nb_parts <<< "$parts"
nb_parts=${nb_parts:-0}
if (( nb_parts >= parts_critical )); then
    signaler $CRITICAL "${nb_parts} parts actives dans ${pire_partition} (INSERT ralentis puis refusés : « Too many parts »)"
elif (( nb_parts >= parts_warning )); then
    signaler $WARNING "${nb_parts} parts actives dans ${pire_partition} (fusions en retard ou insertions trop petites)"
fi

nb_replicas=0
retard_max=0
while IFS=$'\t' read -r table lecture_seule session_expiree retard file; do
    [[ -z "$table" ]] && continue
    nb_replicas=$((nb_replicas + 1))
    (( retard > retard_max )) && retard_max=$retard
    if [[ "$lecture_seule" == "1" || "$session_expiree" == "1" ]]; then
        signaler $CRITICAL "table répliquée ${table} en lecture seule (session Keeper/ZooKeeper perdue)"
    elif (( retard >= retard_critical )); then
        signaler $CRITICAL "réplica ${table} en retard de ${retard} s (${file} tâche(s) en file)"
    elif (( retard >= retard_warning )); then
        signaler $WARNING "réplica ${table} en retard de ${retard} s (${file} tâche(s) en file)"
    fi
done <<< "$replicas"

while IFS=$'\t' read -r mutation age raison; do
    [[ -z "$mutation" ]] && continue
    signaler $WARNING "mutation ${mutation} bloquée depuis ${age} min : ${raison}"
done <<< "$mutations"

while IFS=$'\t' read -r table fichiers erreurs exception; do
    [[ -z "$table" ]] && continue
    if (( erreurs > 0 )); then
        signaler $WARNING "envoi Distributed ${table} en erreur (${erreurs} échec(s), ${fichiers} fichier(s) en attente) : ${exception}"
    else
        signaler $WARNING "envoi Distributed ${table} en retard : ${fichiers} fichier(s) en attente"
    fi
done <<< "$envois"

perfdata="'parts_max'=${nb_parts};${parts_warning};${parts_critical};0 'retard_replicas'=${retard_max}s;${retard_warning};${retard_critical};0 'replicas'=${nb_replicas};;;0"
texte_ok="version ${version}, démarré depuis $((uptime / 86400)) j, au plus ${nb_parts} parts par partition, ${nb_replicas} table(s) répliquée(s), retard maximal ${retard_max} s"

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
