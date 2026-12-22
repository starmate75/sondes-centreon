#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_cassandra.sh
# Description : Supervise un nœud Apache Cassandra par nodetool : nœuds du
#               cluster arrêtés ou en transition, gossip et transport natif
#               du nœud local, compactions en attente, messages abandonnés
#               et indications (hints) en attente
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_cassandra.sh [-H <hote_jmx>] [-p <port_jmx>]
#               [-C <credentials>] [-w <compactions>] [-c <compactions>]
#               [-n <noeuds>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur un nœud : nodetool parle JMX, que Cassandra
# n'ouvre qu'en local par défaut (LOCAL_JMX=yes).
#
# Contrôles :
#   - nœud du cluster DN (Down)                  → CRITICAL
#   - nœud en UJ / UL / UM (arrivée, départ,
#     déplacement)                               → WARNING
#   - moins de nœuds UN que -n                   → CRITICAL (défaut 0 = pas de contrôle)
#   - gossip ou transport natif (CQL) du nœud
#     local désactivé                            → CRITICAL (le nœud ne sert plus
#     les clients alors que le processus tourne)
#   - compactions en attente ≥ -w / -c           (défaut 100 / 500) : au-delà,
#     les lectures parcourent trop de SSTables et ralentissent
#   - messages abandonnés (MUTATION, READ...) depuis le contrôle précédent
#     → WARNING : le nœud est surchargé et a renoncé à des requêtes
#
# Authentification JMX éventuelle (-C, défaut /etc/centreon/cassandra_jmx.conf ;
# absent = JMX sans authentification) :
#   JMX_USER="supervision"
#   JMX_FICHIER_ACCES="/etc/cassandra/jmxremote.password"   (fichier au format nodetool -pwf)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud local, cluster de six nœuds :
#   ./check_bdd_cassandra.sh -n 6
#
#   --- Intégration NRPE ---
#   command[check_cassandra]=/usr/lib/nagios/plugins/check_bdd_cassandra.sh -n 6
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_cassandra
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote_jmx="127.0.0.1"
port_jmx=7199
fichier_creds="/etc/centreon/cassandra_jmx.conf"
creds_explicite=0
compactions_warning=100
compactions_critical=500
noeuds_attendus=0
delai=40

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -H  Hôte JMX (défaut 127.0.0.1)
  -p  Port JMX (défaut 7199)
  -C  Fichier d'identifiants JMX_USER / JMX_FICHIER_ACCES (défaut /etc/centreon/cassandra_jmx.conf)
  -w  Compactions en attente avant WARNING (défaut 100)
  -c  Compactions en attente avant CRITICAL (défaut 500)
  -n  Nombre minimal de nœuds UN dans le cluster (défaut : pas de contrôle)
  -t  Délai maximum en secondes (défaut 60, nodetool démarre une JVM)
AIDE
}

while getopts "H:p:C:w:c:n:t:h" opt; do
    case $opt in
        H) hote_jmx="$OPTARG" ;;
        p) port_jmx="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) compactions_warning="$OPTARG" ;;
        c) compactions_critical="$OPTARG" ;;
        n) noeuds_attendus="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v nodetool >/dev/null 2>&1 || { echo "UNKNOWN - nodetool introuvable"; exit $UNKNOWN; }
nodetool_cmd=(nodetool -h "$hote_jmx" -p "$port_jmx")
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
    [[ -n "${JMX_USER:-}" ]] && nodetool_cmd+=(-u "$JMX_USER" -pwf "$JMX_FICHIER_ACCES")
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
prefixe="Cassandra ${hote_jmx}"

# Lance une sous-commande nodetool et range sa sortie dans la variable nommée
# $1 ; appelée hors sous-shell pour que son exit termine la sonde quand le
# nœud ne répond pas en JMX (processus arrêté ou figé)
nt() {
    local variable=$1 sortie
    shift
    sortie=$(timeout -k 5 "$delai" "${nodetool_cmd[@]}" "$@" 2>&1)
    if (( $? != 0 )); then
        echo "CRITICAL - ${prefixe} : nodetool $1 en échec ($(grep -m1 -iE 'error|exception|refused' <<< "$sortie" | sed -E 's/^.*(Exception|error): ?//I' | cut -c1-140))"
        exit $CRITICAL
    fi
    printf -v "$variable" '%s' "$sortie"
}

nt statut status
nt info info
nt compactions compactionstats
nt tpstats tpstats

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

# Lignes de nodetool status : « UN  10.32.72.1  1.2 GiB  16  ?  hostid  rack1 »
nb_haut=0
nb_total=0
while read -r code adresse _; do
    [[ "$code" =~ ^[UD][NLJM]$ ]] || continue
    nb_total=$((nb_total + 1))
    case $code in
        UN) nb_haut=$((nb_haut + 1)) ;;
        D?) signaler $CRITICAL "nœud ${adresse} arrêté (${code})" ;;
        UJ) signaler $WARNING "nœud ${adresse} en cours d'arrivée (UJ)" ;;
        UL) signaler $WARNING "nœud ${adresse} en cours de départ (UL)" ;;
        UM) signaler $WARNING "nœud ${adresse} en cours de déplacement (UM)" ;;
    esac
done <<< "$statut"
(( noeuds_attendus > 0 && nb_haut < noeuds_attendus )) && signaler $CRITICAL "${nb_haut} nœud(s) UN sur ${noeuds_attendus} attendus"

champ_info() { awk -F': *' -v n="$1" '$1 ~ "^"n" *$" { print $2; exit }' <<< "$info"; }
[[ "$(champ_info 'Gossip active')" != "true" ]] && signaler $CRITICAL "gossip désactivé sur le nœud local (isolé du cluster)"
[[ "$(champ_info 'Native Transport active')" != "true" ]] && signaler $CRITICAL "transport natif désactivé sur le nœud local (plus de clients CQL)"

en_attente=$(awk -F': *' '/^pending tasks/ { print $2 + 0; exit }' <<< "$compactions")
en_attente=${en_attente:-0}
if (( en_attente >= compactions_critical )); then
    signaler $CRITICAL "${en_attente} compaction(s) en attente"
elif (( en_attente >= compactions_warning )); then
    signaler $WARNING "${en_attente} compaction(s) en attente"
fi

# Messages abandonnés : section « Message type  Dropped » de tpstats,
# cumulée depuis le démarrage, comparée au relevé précédent
abandons=$(awk '/^Message type/ { section = 1; next } section && NF >= 2 && $2 ~ /^[0-9]+$/ { total += $2 } END { print total + 0 }' <<< "$tpstats")
fichier_etat="/var/tmp/check_bdd_cassandra_$(id -u)_${hote_jmx}_${port_jmx}.etat"
precedent=""
[[ -r "$fichier_etat" ]] && precedent=$(head -1 "$fichier_etat")
echo "$abandons" > "$fichier_etat" 2>/dev/null
[[ "$precedent" =~ ^[0-9]+$ ]] && (( abandons > precedent )) && signaler $WARNING "$((abandons - precedent)) message(s) abandonné(s) depuis le contrôle précédent (nœud surchargé)"

charge=$(champ_info 'Load')
perfdata="'noeuds_up'=${nb_haut};;${noeuds_attendus}:;0;${nb_total} 'compactions_en_attente'=${en_attente};${compactions_warning};${compactions_critical};0 'messages_abandonnes'=${abandons}c;;;0"
texte_ok="${nb_haut}/${nb_total} nœud(s) UN, gossip et CQL actifs, ${en_attente} compaction(s) en attente, données locales ${charge:-?}"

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
