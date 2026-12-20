#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zookeeper.sh
# Description : Interroge un nœud ZooKeeper par ses commandes de diagnostic :
#               disponibilité, rôle dans l'ensemble, latence des requêtes et
#               nombre de connexions
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_zookeeper.sh -m <disponibilite|role|latence|connexions>
#               [-H <hote>] [-P <port>] [-r <role_attendu>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="disponibilite"
hote="127.0.0.1"
port=2181
role_attendu=""
seuil_warning=""
seuil_critical=""
libelle="ZooKeeper"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        disponibilite le nœud répond « imok » (défaut)
        role          rôle tenu : leader, follower ou standalone
        latence       latence moyenne et maximale des requêtes, en ms
        connexions    connexions clientes établies
  -H  Hôte (défaut 127.0.0.1)
  -P  Port client (défaut 2181)
  -r  Rôle attendu (mode role)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)

Les commandes de diagnostic doivent être autorisées côté serveur
(4lw.commands.whitelist).
AIDE
}

while getopts "m:H:P:r:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) hote="$OPTARG" ;;
        P) port="$OPTARG" ;;
        r) role_attendu="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Les « four letter words » se transmettent en clair sur le port client
interroger() {
    local commande="$1"
    if command -v nc >/dev/null 2>&1; then
        echo "$commande" | timeout "$delai" nc -w "$delai" "$hote" "$port" 2>/dev/null
    elif command -v socat >/dev/null 2>&1; then
        echo "$commande" | timeout "$delai" socat - "TCP:${hote}:${port}" 2>/dev/null
    else
        return 1
    fi
}

command -v nc >/dev/null 2>&1 || command -v socat >/dev/null 2>&1 || \
    { echo "UNKNOWN - nc ou socat requis pour interroger ZooKeeper"; exit $UNKNOWN; }

case "$mode" in
    disponibilite)
        reponse=$(interroger ruok)
        if [[ "$reponse" == "imok" ]]; then
            echo "OK - ${libelle} : le nœud ${hote}:${port} répond imok | 'disponible'=1;;;0;1"
            exit $OK
        fi
        # Une commande refusée n'est pas une panne : le serveur peut l'avoir désactivée
        if [[ -n "$reponse" ]]; then
            echo "UNKNOWN - ${libelle} : réponse inattendue à ruok (commande peut-être non autorisée)"
            exit $UNKNOWN
        fi
        echo "CRITICAL - ${libelle} : ${hote}:${port} ne répond pas | 'disponible'=0;;;0;1"
        exit $CRITICAL
        ;;

    role|latence|connexions)
        reponse=$(interroger mntr)
        if [[ -z "$reponse" ]]; then
            echo "CRITICAL - ${libelle} : ${hote}:${port} ne répond pas"
            exit $CRITICAL
        fi
        if echo "$reponse" | grep -qi 'is not executed because it is not in the whitelist'; then
            echo "UNKNOWN - ${libelle} : commande mntr non autorisée (4lw.commands.whitelist)"
            exit $UNKNOWN
        fi

        valeur() { echo "$reponse" | awk -v cle="$1" '$1 == cle { print $2 }' | head -1; }

        case "$mode" in
            role)
                etat=$(valeur zk_server_state)
                [[ -z "$etat" ]] && { echo "UNKNOWN - ${libelle} : rôle non publié"; exit $UNKNOWN; }
                perfdata="'leader'=$([[ "$etat" == "leader" ]] && echo 1 || echo 0);;;0;1"
                if [[ -n "$role_attendu" ]] && [[ "$etat" != "$role_attendu" ]]; then
                    echo "CRITICAL - ${libelle} : rôle ${etat}, ${role_attendu} attendu | ${perfdata}"
                    exit $CRITICAL
                fi
                abonnes=$(valeur zk_followers)
                complement=""
                [[ -n "$abonnes" ]] && complement=", ${abonnes} follower(s)"
                echo "OK - ${libelle} : rôle ${etat}${complement} | ${perfdata}"
                exit $OK
                ;;
            latence)
                [[ -z "$seuil_warning"  ]] && seuil_warning=100
                [[ -z "$seuil_critical" ]] && seuil_critical=500
                moyenne=$(valeur zk_avg_latency)
                maximum=$(valeur zk_max_latency)
                [[ -z "$moyenne" ]] && { echo "UNKNOWN - ${libelle} : latence non publiée"; exit $UNKNOWN; }
                perfdata="'latence_moyenne'=${moyenne}ms;${seuil_warning};${seuil_critical};0 'latence_max'=${maximum:-0}ms;;;0"

                if awk -v v="$moyenne" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
                    echo "CRITICAL - ${libelle} : latence moyenne ${moyenne} ms (max ${maximum:-?} ms) | ${perfdata}"; exit $CRITICAL
                elif awk -v v="$moyenne" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
                    echo "WARNING - ${libelle} : latence moyenne ${moyenne} ms (max ${maximum:-?} ms) | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : latence moyenne ${moyenne} ms (max ${maximum:-?} ms) | ${perfdata}"
                exit $OK
                ;;
            connexions)
                [[ -z "$seuil_warning"  ]] && seuil_warning=500
                [[ -z "$seuil_critical" ]] && seuil_critical=1000
                connexions=$(valeur zk_num_alive_connections)
                noeuds=$(valeur zk_znode_count)
                [[ -z "$connexions" ]] && { echo "UNKNOWN - ${libelle} : connexions non publiées"; exit $UNKNOWN; }
                perfdata="'connexions'=${connexions};${seuil_warning};${seuil_critical};0 'znodes'=${noeuds:-0};;;0"

                if [[ "$connexions" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${connexions} connexion(s) cliente(s) | ${perfdata}"; exit $CRITICAL
                elif [[ "$connexions" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${connexions} connexion(s) cliente(s) | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${connexions} connexion(s) cliente(s), ${noeuds:-?} znode(s) | ${perfdata}"
                exit $OK
                ;;
        esac
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (disponibilite, role, latence, connexions)"
        exit $UNKNOWN
        ;;
esac
