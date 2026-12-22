#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_replication.sh
# Description : Supervise la réplication par flux PostgreSQL, depuis le primaire
#               (retard des standbys en octets) ou depuis le standby (retard
#               d'application en secondes), et signale les slots inactifs
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_replication.sh -M <primaire|standby|slots>
#               [-H <hote>] [-P <port>] [-u <utilisateur>] [-p <motdepasse>]
#               [-d <base>] [-n <nb_standbys>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode=""
hote=""
port=""
utilisateur=""
motdepasse=""
base="postgres"
nb_standbys=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -M <mode> [options]

  -M  Mode (obligatoire) :
        primaire retard des standbys connectés, en Mo (seuils en Mo)
        standby  retard d'application sur le standby, en secondes
        slots    slots de réplication inactifs, qui font gonfler les WAL
  -H  Hôte
  -P  Port
  -u  Utilisateur
  -p  Mot de passe (préférer ~/.pgpass)
  -d  Base de connexion (défaut postgres)
  -n  Nombre de standbys attendus (mode primaire)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "M:H:P:u:p:d:n:w:c:l:t:h" opt; do
    case $opt in
        M) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        d) base="$OPTARG" ;;
        n) nb_standbys="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$mode" ]] && { echo "UNKNOWN - Mode manquant (-M)"; exit $UNKNOWN; }
command -v psql >/dev/null 2>&1 || { echo "UNKNOWN - psql introuvable"; exit $UNKNOWN; }

arguments=(-t -A -F$'\t' -q)
[[ -n "$hote"        ]] && arguments+=(-h "$hote")
[[ -n "$port"        ]] && arguments+=(-p "$port")
[[ -n "$utilisateur" ]] && arguments+=(-U "$utilisateur")
[[ -n "$motdepasse"  ]] && export PGPASSWORD="$motdepasse"

# Exécute une requête et retourne sa sortie brute
interroger() {
    timeout "$delai" psql "${arguments[@]}" -d "$base" -c "$1" 2>&1
}

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" 'BEGIN { exit !(v >= s) }'
}

case "$mode" in
    primaire)
        [[ -z "$libelle" ]] && libelle="Réplication PostgreSQL"
        [[ -z "$seuil_warning"  ]] && seuil_warning=100
        [[ -z "$seuil_critical" ]] && seuil_critical=1000

        sortie=$(interroger "SELECT COUNT(*),
                    COALESCE(MAX(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn))/1048576.0, 0),
                    COUNT(replay_lsn),
                    COALESCE(string_agg(application_name||':'||state, ' / '), '')
               FROM pg_stat_replication;")
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        IFS=$'\t' read -r nombre retard_mo lisibles detail <<< "$(echo "$sortie" | head -1)"
        retard_mo=$(awk -v v="${retard_mo:-0}" 'BEGIN{ printf "%.2f", v }')
        perfdata="'retard'=${retard_mo}MB;${seuil_warning};${seuil_critical};0 'standbys'=${nombre:-0};;;0"

        if [[ "${nombre:-0}" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun standby connecté | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ -n "$nb_standbys" ]] && [[ "$nombre" -lt "$nb_standbys" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} standby(s) connecté(s) au lieu de ${nb_standbys} (${detail}) | ${perfdata}"
            exit $CRITICAL
        fi
        # Sans le rôle pg_monitor, les positions WAL sont NULL : le retard vaudrait toujours 0
        if [[ "${lisibles:-0}" -eq 0 ]]; then
            echo "UNKNOWN - ${libelle} : ${nombre} standby(s) mais positions WAL masquées, le compte doit avoir le rôle pg_monitor"
            exit $UNKNOWN
        fi
        if depasse "$retard_mo" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${retard_mo} Mo de retard (${detail}) | ${perfdata}"; exit $CRITICAL
        elif depasse "$retard_mo" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${retard_mo} Mo de retard (${detail}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} standby(s), ${retard_mo} Mo de retard (${detail}) | ${perfdata}"
        exit $OK
        ;;

    standby)
        [[ -z "$libelle" ]] && libelle="Standby PostgreSQL"
        [[ -z "$seuil_warning"  ]] && seuil_warning=30
        [[ -z "$seuil_critical" ]] && seuil_critical=300

        sortie=$(interroger "SELECT pg_is_in_recovery(),
                    CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn() THEN 0
                         ELSE COALESCE(EXTRACT(EPOCH FROM (now() - pg_last_xact_replay_timestamp()))::int, 0) END,
                    COALESCE((SELECT count(*) FROM pg_stat_wal_receiver), 0);")
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        IFS=$'\t' read -r en_recuperation retard recepteurs <<< "$(echo "$sortie" | head -1)"

        if [[ "$en_recuperation" != "t" ]]; then
            echo "UNKNOWN - ${libelle} : cette instance est un primaire, pas un standby"
            exit $UNKNOWN
        fi
        perfdata="'retard'=${retard}s;${seuil_warning};${seuil_critical};0 'recepteur_wal'=${recepteurs};;;0;1"

        if [[ "${recepteurs:-0}" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun récepteur WAL actif, le standby ne reçoit plus rien | ${perfdata}"
            exit $CRITICAL
        fi
        if depasse "$retard" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${retard}s de retard d'application | ${perfdata}"; exit $CRITICAL
        elif depasse "$retard" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${retard}s de retard d'application | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${retard}s de retard d'application, récepteur WAL actif | ${perfdata}"
        exit $OK
        ;;

    slots)
        [[ -z "$libelle" ]] && libelle="Slots de réplication"
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1

        sortie=$(interroger "SELECT COUNT(*) FILTER (WHERE NOT active),
                    COUNT(*),
                    COALESCE(MAX(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn))/1048576.0, 0),
                    COALESCE(string_agg(slot_name, ' ') FILTER (WHERE NOT active), '')
               FROM pg_replication_slots;")
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        IFS=$'\t' read -r inactifs total retenu_mo noms <<< "$(echo "$sortie" | head -1)"
        retenu_mo=$(awk -v v="${retenu_mo:-0}" 'BEGIN{ printf "%.2f", v }')
        perfdata="'slots_inactifs'=${inactifs:-0};${seuil_warning};${seuil_critical};0 'slots_total'=${total:-0};;;0 'wal_retenus'=${retenu_mo}MB;;;0"

        if [[ "${total:-0}" -eq 0 ]]; then
            echo "OK - ${libelle} : aucun slot déclaré | ${perfdata}"
            exit $OK
        fi
        # Un slot inactif fait grossir les WAL jusqu'à saturer le disque du primaire
        if [[ "${inactifs:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${inactifs}/${total} slot(s) inactif(s) (${noms}), ${retenu_mo} Mo de WAL retenus | ${perfdata}"
            exit $CRITICAL
        elif [[ "${inactifs:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${inactifs}/${total} slot(s) inactif(s) (${noms}) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} slot(s), tous actifs, ${retenu_mo} Mo de WAL retenus | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (primaire, standby, slots)"
        exit $UNKNOWN
        ;;
esac
