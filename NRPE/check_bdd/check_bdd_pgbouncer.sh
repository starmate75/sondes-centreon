#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_pgbouncer.sh
# Description : Supervise un pooler PgBouncer par sa console d'administration :
#               clients en attente d'une connexion serveur, durée d'attente
#               du plus ancien, et occupation de max_client_conn
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_pgbouncer.sh <hote> [-p <port>] [-C <credentials>]
#               [-w <clients>] [-c <clients>] [-W <s>] [-X <s>]
#               [-o <%>] [-O <%>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# PgBouncer ouvre vers PostgreSQL au plus default_pool_size connexions par
# couple base/utilisateur. Quand elles sont toutes prises, les clients
# suivants attendent (cl_waiting) : l'application ne voit pas d'erreur, elle
# ralentit, jusqu'à query_wait_timeout où sa requête est rejetée. Les
# requêtes lentes côté base, une transaction qui garde une connexion en mode
# transaction, ou un pool sous-dimensionné donnent tous ce symptôme ; le
# temps d'attente du plus ancien client (maxwait) le chiffre.
#
# Contrôles (tous pools confondus, le pire pool est nommé) :
#   - clients en attente      ≥ -w / -c   (défaut 1 / 20)
#   - attente du plus ancien  ≥ -W / -X s (défaut 2 / 10)
#   - clients connectés       ≥ -o / -O % de max_client_conn (défaut 80 / 95)
# Le pool « pgbouncer » (la console elle-même) est ignoré.
#
# Compte requis : listé dans admin_users ou stats_users de pgbouncer.ini.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pgbouncer_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   PgBouncer local :
#   ./check_bdd_pgbouncer.sh 127.0.0.1
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_pgbouncer.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=6432
fichier_creds="/etc/centreon/pgbouncer_credentials.conf"
creds_explicite=0
attente_warning=1
attente_critical=20
duree_warning=2
duree_critical=10
occupation_warning=80
occupation_critical=95
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse de PgBouncer ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 6432)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/pgbouncer_credentials.conf)
  -w  Clients en attente avant WARNING (défaut 1)
  -c  Clients en attente avant CRITICAL (défaut 20)
  -W  Attente du plus ancien client avant WARNING, en secondes (défaut 2)
  -X  Attente du plus ancien client avant CRITICAL, en secondes (défaut 10)
  -o  Occupation de max_client_conn avant WARNING, en % (défaut 80)
  -O  Occupation de max_client_conn avant CRITICAL, en % (défaut 95)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:w:c:W:X:o:O:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) attente_warning="$OPTARG" ;;
        c) attente_critical="$OPTARG" ;;
        W) duree_warning="$OPTARG" ;;
        X) duree_critical="$OPTARG" ;;
        o) occupation_warning="$OPTARG" ;;
        O) occupation_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (premier argument : adresse, localhost ou répertoire du socket)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'hôte doit être le premier argument)"; exit $UNKNOWN; }
command -v psql >/dev/null 2>&1 || { echo "UNKNOWN - psql introuvable (postgresql-client)"; exit $UNKNOWN; }

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
    [[ -n "${PGUSER:-}" ]] && export PGUSER
    [[ -n "${PGPASSWORD:-}" ]] && export PGPASSWORD
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

# Exécute une requête SQL dans une base ; champs séparés par 0x1f, une
# tabulation lue par read fusionnerait les champs vides
requete() {
    PGCONNECT_TIMEOUT="$delai" timeout -k 2 $((delai + 5)) psql -X -q -t -A -F "$SEP" -v ON_ERROR_STOP=1 \
        -h "$hote" -p "$port" -d "$1" -c "$2" 2>&1
}

# Sort en CRITICAL avec la première ligne d'erreur de psql
echec_connexion() {
    [[ -z "$1" ]] && set -- "aucune réponse dans le délai imparti"
    echo "CRITICAL - PostgreSQL ${hote}:${port} : $(head -1 <<< "$1" | sed -E 's/^(psql: )?(error: )?//' | cut -c1-150)"
    exit $CRITICAL
}

# Liste les bases ouvertes aux connexions, hors modèles, ou la seule base -b
lister_bases() {
    if [[ -n "${base_unique:-}" ]]; then
        echo "$base_unique"
        return 0
    fi
    requete "$base" "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1"
}

# Sort en CRITICAL avec la première ligne d'erreur de psql
echec_connexion() {
    [[ -z "$1" ]] && set -- "aucune réponse dans le délai imparti"
    echo "CRITICAL - PgBouncer ${hote}:${port} : $(head -1 <<< "$1" | sed -E 's/^(psql: )?(error: )?//' | cut -c1-150)"
    exit $CRITICAL
}

# La console PgBouncer n'accepte que le protocole simple : pas de -v, et les
# colonnes de SHOW POOLS changent selon la version, d'où la lecture par
# en-tête
console() {
    PGCONNECT_TIMEOUT="$delai" timeout -k 2 $((delai + 5)) psql -X -q -A -F "$SEP" \
        -h "$hote" -p "$port" -d pgbouncer -c "$1" 2>&1
}

pools=$(console "SHOW POOLS") || echec_connexion "$pools"
grep -q "cl_waiting" <<< "$pools" || echec_connexion "réponse inattendue à SHOW POOLS : $(head -1 <<< "$pools")"
config=$(console "SHOW CONFIG") || echec_connexion "$config"
listes=$(console "SHOW LISTS") || echec_connexion "$listes"

max_clients=$(awk -F "$SEP" '$1 == "max_client_conn" { print $2 }' <<< "$config")
clients=$(awk -F "$SEP" '$1 == "used_clients" { print $2 }' <<< "$listes")

# Pire pool : clients en attente cumulés et plus longue attente (maxwait en
# secondes + maxwait_us)
read -r total_attente pire_attente pire_pool nb_pools <<< "$(awk -F "$SEP" '
    NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
    /^\(/ { next }
    $col["database"] == "pgbouncer" { next }
    {
        n++
        attente += $col["cl_waiting"]
        w = $col["maxwait"] + ("maxwait_us" in col ? $col["maxwait_us"] / 1000000 : 0)
        if (w > pire) { pire = w; nom = $col["database"] "/" $col["user"] }
        else if (nom == "" && $col["cl_waiting"] > 0) nom = $col["database"] "/" $col["user"]
    }
    END { printf "%d %.1f %s %d\n", attente, pire, (nom == "" ? "-" : nom), n }' <<< "$pools")"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

pire_entier=${pire_attente%.*}
if (( total_attente >= attente_critical )); then
    signaler $CRITICAL "${total_attente} client(s) en attente d'une connexion serveur (pire pool ${pire_pool})"
elif (( total_attente >= attente_warning )); then
    signaler $WARNING "${total_attente} client(s) en attente d'une connexion serveur (pire pool ${pire_pool})"
fi
if (( pire_entier >= duree_critical )); then
    signaler $CRITICAL "un client attend depuis ${pire_attente} s (${pire_pool})"
elif (( pire_entier >= duree_warning )); then
    signaler $WARNING "un client attend depuis ${pire_attente} s (${pire_pool})"
fi
occupation=0
if [[ "$max_clients" =~ ^[0-9]+$ && "$clients" =~ ^[0-9]+$ ]] && (( max_clients > 0 )); then
    occupation=$((clients * 100 / max_clients))
    if (( occupation >= occupation_critical )); then
        signaler $CRITICAL "${clients} clients sur ${max_clients} autorisés (${occupation} %)"
    elif (( occupation >= occupation_warning )); then
        signaler $WARNING "${clients} clients sur ${max_clients} autorisés (${occupation} %)"
    fi
fi

perfdata="'en_attente'=${total_attente};${attente_warning};${attente_critical};0 'attente_max'=${pire_attente}s;${duree_warning};${duree_critical};0 'clients'=${clients:-0};;;0;${max_clients} 'occupation'=${occupation}%;${occupation_warning};${occupation_critical};0;100"
prefixe="PgBouncer ${hote}:${port}"
texte_ok="${nb_pools} pool(s), ${total_attente} client(s) en attente, ${clients:-0}/${max_clients} clients connectés"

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
