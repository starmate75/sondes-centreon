#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_redis_persistance.sh
# Description : Vérifie la persistance d'un serveur Redis ou Valkey : dernier
#               instantané RDB réussi et son âge, état du journal AOF
#               (écriture, réécriture, fsync en retard), et présence d'une
#               persistance configurée
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_redis_persistance.sh <hote> [-p <port>]
#               [-C <credentials>] [-w <heures>] [-c <heures>] [-n]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand un BGSAVE échoue (disque plein, fork refusé faute de mémoire avec
# vm.overcommit_memory=0, droits sur le répertoire), Redis continue de
# servir... puis, avec stop-writes-on-bgsave-error (défaut yes), refuse
# toutes les écritures : « MISCONF Redis is configured to save RDB
# snapshots, but it's currently unable to persist to disk ». Si l'option est
# désactivée, il accepte tout et ne sauvegarde plus rien : un redémarrage
# fait perdre tout ce qui a été écrit depuis le dernier instantané réussi.
#
# Contrôles :
#   - dernier BGSAVE en échec                          → CRITICAL
#   - écriture ou réécriture AOF en échec              → CRITICAL
#   - fsync AOF retardés depuis le contrôle précédent  → WARNING (disque trop lent)
#   - modifications non sauvegardées depuis ≥ -w / -c h → WARNING / CRITICAL
#     (défaut 2 / 6 ; ignoré quand l'AOF est actif, qui persiste en continu)
#   - aucune persistance (ni save ni AOF)              → WARNING, sauf -n
#     (instance de cache assumée)
# Chargement en cours (redémarrage) → WARNING.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/redis_credentials.conf,
# commun aux autres sondes Redis ; absent = sans mot de passe) :
#   REDIS_USER="supervision"     (ACL Redis 6 et plus, facultatif)
#   REDIS_PASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local :
#   ./check_bdd_redis_persistance.sh 127.0.0.1
#
#   Instance de cache sans persistance voulue :
#   ./check_bdd_redis_persistance.sh 10.32.72.134 -n
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_redis_persistance.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=6379
fichier_creds="/etc/centreon/redis_credentials.conf"
creds_explicite=0
age_warning=2
age_critical=6
sans_persistance_ok=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, ou chemin du socket Unix (premier argument)
  -p  Port (défaut 6379)
  -C  Fichier d'identifiants REDIS_USER / REDIS_PASSWORD (défaut /etc/centreon/redis_credentials.conf)
  -w  Modifications non sauvegardées depuis tant d'heures avant WARNING (défaut 2)
  -c  Modifications non sauvegardées depuis tant d'heures avant CRITICAL (défaut 6)
  -n  Accepter l'absence de persistance (instance de cache)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:nt:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
        n) sans_persistance_ok=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }
command -v redis-cli >/dev/null 2>&1 || { echo "UNKNOWN - redis-cli introuvable"; exit $UNKNOWN; }

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

# Le mot de passe passe par REDISCLI_AUTH : jamais dans la liste des processus
if [[ "$hote" == /* ]]; then
    cli=(redis-cli -s "$hote")
else
    cli=(redis-cli -h "$hote" -p "$port")
fi
[[ -n "${REDIS_USER:-}" ]] && cli+=(--user "$REDIS_USER")
[[ -n "${REDIS_PASSWORD:-}" ]] && export REDISCLI_AUTH="$REDIS_PASSWORD"

prefixe="Redis ${hote}:${port}"
[[ "$hote" == /* ]] && prefixe="Redis ${hote}"
info=$(timeout -k 2 "$delai" "${cli[@]}" INFO persistence 2>&1 | tr -d '\r')
code=$?
if (( code != 0 )) || ! grep -q '^rdb_last_bgsave_status:' <<< "$info"; then
    echo "CRITICAL - ${prefixe} : $(grep -v '^$' <<< "$info" | head -1 | sed 's/^Could not connect to Redis at //' | cut -c1-150)"
    exit $CRITICAL
fi
champ() { awk -F: -v n="$1" '$1 == n { print $2 }' <<< "$info"; }

# CONFIG peut être renommée ou interdite par ACL : sans elle, la présence
# d'une politique save se déduit de l'activité RDB
reponse_config=$(timeout -k 2 "$delai" "${cli[@]}" CONFIG GET save 2>/dev/null | tr -d '\r')
config_lisible=1
regles_save=""
if [[ "$(head -1 <<< "$reponse_config")" == "save" ]]; then
    config_lisible=0
    regles_save=$(sed -n 2p <<< "$reponse_config")
fi
version=$(timeout -k 2 "$delai" "${cli[@]}" INFO server 2>/dev/null | tr -d '\r' | awk -F: '$1 == "redis_version" || $1 == "valkey_version" { print $1 "=" $2; exit }')
[[ "$version" == valkey_version=* ]] && prefixe="Valkey ${prefixe#Redis }"
etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

maintenant=$(date +%s)
derniere=$(champ rdb_last_save_time)
modifications=$(champ rdb_changes_since_last_save)
aof=$(champ aof_enabled)
age_s=$((maintenant - derniere))
age_h=$((age_s / 3600))

[[ "$(champ loading)" == "1" ]] && signaler $WARNING "chargement des données en cours (redémarrage)"
[[ "$(champ rdb_last_bgsave_status)" != "ok" ]] && signaler $CRITICAL "dernier instantané RDB (BGSAVE) en échec, écritures refusées si stop-writes-on-bgsave-error"
if [[ "$aof" == "1" ]]; then
    [[ "$(champ aof_last_write_status)" != "ok" ]] && signaler $CRITICAL "écriture du journal AOF en échec"
    [[ "$(champ aof_last_bgrewrite_status)" != "ok" ]] && signaler $CRITICAL "dernière réécriture du journal AOF en échec"
fi

if [[ "$aof" != "1" && -z "$regles_save" && $config_lisible -eq 0 ]]; then
    (( sans_persistance_ok == 0 )) && signaler $WARNING "aucune persistance configurée (ni save ni AOF) : tout est perdu au redémarrage"
elif [[ "$aof" != "1" ]] && (( modifications > 0 )); then
    if (( age_h >= age_critical )); then
        signaler $CRITICAL "${modifications} modification(s) non sauvegardée(s) depuis ${age_h} h"
    elif (( age_h >= age_warning )); then
        signaler $WARNING "${modifications} modification(s) non sauvegardée(s) depuis ${age_h} h"
    fi
fi

# fsync retardés : compteur cumulé, jugé par rapport au relevé précédent
retards=$(champ aof_delayed_fsync)
if [[ -n "$retards" ]]; then
    nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
    fichier_etat="/var/tmp/check_bdd_redis_persistance_$(id -u)_${nom_hote%_}_${port}.etat"
    precedent=""
    [[ -r "$fichier_etat" ]] && precedent=$(head -1 "$fichier_etat")
    echo "$retards" > "$fichier_etat" 2>/dev/null
    [[ "$precedent" =~ ^[0-9]+$ ]] && (( retards > precedent )) && signaler $WARNING "$((retards - precedent)) fsync AOF retardé(s) depuis le contrôle précédent (disque trop lent)"
fi

mode="RDB"
[[ "$aof" == "1" ]] && mode="AOF"
[[ "$aof" == "1" && -n "$regles_save" ]] && mode="RDB + AOF"
[[ "$aof" != "1" && -z "$regles_save" && $config_lisible -eq 0 ]] && mode="aucune"
perfdata="'age_instantane'=${age_s}s;$((age_warning * 3600));$((age_critical * 3600));0 'non_sauvegardees'=${modifications};;;0"
[[ "$mode" == "aucune" ]] && texte_ok="aucune persistance (instance de cache assumée)" || texte_ok="persistance ${mode}, dernier instantané il y a $((age_s / 60)) min, ${modifications} modification(s) depuis"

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
