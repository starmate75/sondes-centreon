#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_redis_cluster.sh
# Description : Supervise une topologie Redis en haute disponibilité : état d'un
#               cluster Redis Cluster (slots, nœuds), santé d'un couple
#               maître/réplique et surveillance par Sentinel
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_bdd_redis_cluster.sh -m <cluster|replication|sentinel>
#               [-H <hote>] [-P <port>] [-a <motdepasse>] [-n <nom_maitre>]
#               [-N <nb_attendu>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode=""
hote="127.0.0.1"
port=""
motdepasse=""
nom_maitre="mymaster"
nb_attendu=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode (obligatoire) :
        cluster     état global du cluster, slots couverts et nœuds en panne
        replication rôle du nœud, répliques connectées et retard de synchronisation
        sentinel    quorum Sentinel et disponibilité du maître surveillé
  -H  Hôte (défaut 127.0.0.1)
  -P  Port (défaut 6379, ou 26379 en mode sentinel)
  -a  Mot de passe
  -n  Nom du maître surveillé par Sentinel (défaut mymaster)
  -N  Nombre attendu de nœuds (cluster) ou de répliques (replication)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 10)

Prérequis : redis-cli dans le PATH.
AIDE
}

while getopts "m:H:P:a:n:N:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        a) motdepasse="$OPTARG" ;;
        n) nom_maitre="$OPTARG" ;;
        N) nb_attendu="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$mode" ]] && { echo "UNKNOWN - Mode manquant (-m)"; exit $UNKNOWN; }
command -v redis-cli >/dev/null 2>&1 || { echo "UNKNOWN - redis-cli introuvable"; exit $UNKNOWN; }
if [[ -z "$port" ]]; then
    [[ "$mode" == "sentinel" ]] && port=26379 || port=6379
fi
[[ -z "$libelle" ]] && libelle="Redis"

arguments=(-h "$hote" -p "$port" --no-raw)
[[ -n "$motdepasse" ]] && export REDISCLI_AUTH="$motdepasse"

# Exécute une commande Redis et retourne sa sortie
redis() {
    timeout "$delai" redis-cli -h "$hote" -p "$port" "$@" 2>&1
}

case "$mode" in
    cluster)
        sortie=$(redis cluster info)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'connection refused|could not connect|NOAUTH|WRONGPASS'; then
            echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi
        if echo "$sortie" | grep -qi 'cluster support disabled'; then
            echo "UNKNOWN - ${libelle} : le mode cluster n'est pas activé sur cette instance"
            exit $UNKNOWN
        fi

        valeur() { echo "$sortie" | tr -d '\r' | awk -F: -v cle="$1" '$1 == cle { print $2 }' | head -1; }
        etat=$(valeur cluster_state)
        slots_ok=$(valeur cluster_slots_assigned)
        slots_perdus=$(valeur cluster_slots_pfail)
        slots_echec=$(valeur cluster_slots_fail)
        noeuds=$(valeur cluster_known_nodes)
        tailles=$(valeur cluster_size)

        [[ -z "$etat" ]] && { echo "UNKNOWN - ${libelle} : réponse illisible"; exit $UNKNOWN; }
        perfdata="'slots_assignes'=${slots_ok:-0};;;0;16384 'noeuds'=${noeuds:-0};;;0 'slots_en_echec'=${slots_echec:-0};;;0"

        if [[ "$etat" != "ok" ]]; then
            echo "CRITICAL - ${libelle} : cluster en état ${etat}, ${slots_echec:-0} slot(s) en échec | ${perfdata}"
            exit $CRITICAL
        fi
        # Les 16384 slots doivent tous être couverts, sinon une partie des clés est inaccessible
        if [[ "${slots_ok:-0}" -lt 16384 ]]; then
            echo "CRITICAL - ${libelle} : ${slots_ok}/16384 slots assignés | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ -n "$nb_attendu" ]] && [[ "${noeuds:-0}" -ne "$nb_attendu" ]]; then
            echo "CRITICAL - ${libelle} : ${noeuds} nœud(s) au lieu de ${nb_attendu} attendus | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "${slots_perdus:-0}" -gt 0 ]]; then
            echo "WARNING - ${libelle} : ${slots_perdus} slot(s) en défaillance probable | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : cluster ok, ${tailles:-?} maître(s), ${noeuds} nœud(s), 16384 slots couverts | ${perfdata}"
        exit $OK
        ;;

    replication)
        [[ -z "$seuil_warning"  ]] && seuil_warning=30
        [[ -z "$seuil_critical" ]] && seuil_critical=300
        sortie=$(redis info replication)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'connection refused|could not connect|NOAUTH|WRONGPASS'; then
            echo "CRITICAL - ${libelle} : connexion impossible ($(echo "$sortie" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi

        valeur() { echo "$sortie" | tr -d '\r' | awk -F: -v cle="$1" '$1 == cle { print $2 }' | head -1; }
        role=$(valeur role)
        [[ -z "$role" ]] && { echo "UNKNOWN - ${libelle} : réponse illisible"; exit $UNKNOWN; }

        if [[ "$role" == "master" ]]; then
            repliques=$(valeur connected_slaves)
            perfdata="'repliques'=${repliques:-0};;;0"
            if [[ -n "$nb_attendu" ]] && [[ "${repliques:-0}" -lt "$nb_attendu" ]]; then
                echo "CRITICAL - ${libelle} : maître avec ${repliques} réplique(s) au lieu de ${nb_attendu} | ${perfdata}"
                exit $CRITICAL
            fi
            if [[ "${repliques:-0}" -eq 0 ]]; then
                echo "WARNING - ${libelle} : maître sans aucune réplique connectée | ${perfdata}"
                exit $WARNING
            fi
            echo "OK - ${libelle} : maître, ${repliques} réplique(s) connectée(s) | ${perfdata}"
            exit $OK
        fi

        lien=$(valeur master_link_status)
        retard=$(valeur master_last_io_seconds_ago)
        maitre=$(valeur master_host)
        synchronisation=$(valeur master_sync_in_progress)
        perfdata="'retard'=${retard:-0}s;${seuil_warning};${seuil_critical};0 'lien_actif'=$([[ "$lien" == "up" ]] && echo 1 || echo 0);;;0;1"

        if [[ "$lien" != "up" ]]; then
            echo "CRITICAL - ${libelle} : réplique déconnectée de son maître ${maitre:-?} (lien ${lien:-?}) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "${synchronisation:-0}" == "1" ]]; then
            echo "WARNING - ${libelle} : resynchronisation complète en cours depuis ${maitre:-?} | ${perfdata}"
            exit $WARNING
        fi
        if [[ "${retard:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${retard}s depuis le dernier échange avec ${maitre} | ${perfdata}"; exit $CRITICAL
        elif [[ "${retard:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${retard}s depuis le dernier échange avec ${maitre} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : réplique de ${maitre}, lien actif, ${retard}s depuis le dernier échange | ${perfdata}"
        exit $OK
        ;;

    sentinel)
        sortie=$(redis sentinel master "$nom_maitre")
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'connection refused|could not connect|no such master'; then
            echo "CRITICAL - ${libelle} : Sentinel injoignable ou maître ${nom_maitre} inconnu"
            exit $CRITICAL
        fi

        # La réponse est une liste plate clé/valeur sur des lignes successives
        valeur() {
            echo "$sortie" | tr -d '"' | sed 's/^[0-9]*)[[:space:]]*//' | \
                awk -v cle="$1" 'trouve { print; exit } $0 == cle { trouve=1 }'
        }
        drapeaux=$(valeur flags)
        sentinelles=$(valeur num-other-sentinels)
        repliques=$(valeur num-slaves)
        quorum=$(valeur quorum)
        adresse=$(valeur ip)

        [[ -z "$drapeaux" ]] && { echo "UNKNOWN - ${libelle} : réponse Sentinel illisible"; exit $UNKNOWN; }
        total_sentinelles=$(( ${sentinelles:-0} + 1 ))
        perfdata="'sentinelles'=${total_sentinelles};;;0 'repliques'=${repliques:-0};;;0 'quorum'=${quorum:-0};;;0"

        if echo "$drapeaux" | grep -qiE 's_down|o_down'; then
            echo "CRITICAL - ${libelle} : maître ${nom_maitre} (${adresse}) signalé en panne (${drapeaux}) | ${perfdata}"
            exit $CRITICAL
        fi
        # Sans assez de sentinelles, aucune bascule ne pourra être décidée
        if [[ -n "$quorum" ]] && [[ "$total_sentinelles" -lt "$quorum" ]]; then
            echo "CRITICAL - ${libelle} : ${total_sentinelles} sentinelle(s) pour un quorum de ${quorum}, bascule impossible | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "${repliques:-0}" -eq 0 ]]; then
            echo "WARNING - ${libelle} : maître ${nom_maitre} sans réplique, aucune bascule possible | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : maître ${nom_maitre} (${adresse}) sain, ${total_sentinelles} sentinelle(s), ${repliques} réplique(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (cluster, replication, sentinel)"
        exit $UNKNOWN
        ;;
esac
