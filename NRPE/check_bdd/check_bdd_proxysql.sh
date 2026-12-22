#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_proxysql.sh
# Description : Supervise un proxy ProxySQL par son interface
#               d'administration : état des serveurs MySQL de chaque groupe
#               d'hôtes (ONLINE, SHUNNED, OFFLINE), groupe sans serveur
#               disponible, erreurs de connexion vers les serveurs et latence
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_proxysql.sh <hote> [-p <port>] [-C <credentials>]
#               [-g <groupes>] [-l <ms>] [-L <ms>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# ProxySQL retire de lui-même un serveur qui ne répond plus (SHUNNED) ou
# qu'un moniteur déclare indisponible (réplica en retard au-delà de
# max_replication_lag, nœud Galera désynchronisé, lecteur devenu écrivain).
# L'application n'en voit rien tant qu'il reste un serveur dans le groupe ;
# quand le dernier tombe, toutes ses requêtes échouent. La sonde lit la
# configuration réellement appliquée (runtime_mysql_servers) :
#   - groupe d'hôtes sans aucun serveur ONLINE       → CRITICAL
#   - serveur SHUNNED ou OFFLINE_HARD                → WARNING
#   - serveur OFFLINE_SOFT (retrait volontaire)      → indiqué dans la sortie
#   - erreurs de connexion vers un serveur depuis le
#     contrôle précédent (stats_mysql_connection_pool) → WARNING
#   - latence de ping d'un serveur ONLINE ≥ -l / -L ms → WARNING / CRITICAL
#     (désactivé par défaut)
# -g restreint le contrôle à certains groupes d'hôtes (numéros séparés par
# des virgules), par exemple le groupe d'écriture seul.
#
# Compte requis : un compte de admin_credentials ou stats_credentials de
# ProxySQL (le compte admin par défaut n'accepte que les connexions locales).
# ProxySQL sert sur 6032 un certificat autosigné, généré au premier
# démarrage : le client MariaDB 11.4 et plus, qui vérifie le certificat par
# défaut, refuse alors la connexion (« The certificate is NOT trusted »).
# Ajouter disable-ssl-verify-server-cert au fichier d'identifiants, ou y
# déclarer l'autorité (ssl-ca) si le certificat a été remplacé.
#
# Fichier d'identifiants (-C, défaut /etc/centreon/proxysql_credentials.cnf,
# au format my.cnf) :
#   [client]
#   user=stats
#   password=...
#   disable-ssl-verify-server-cert
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Proxy local :
#   ./check_bdd_proxysql.sh 127.0.0.1
#
#   Groupe d'écriture 10 seulement :
#   ./check_bdd_proxysql.sh 10.32.72.72 -g 10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_proxysql.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
libelle_moteur="ProxySQL"
port=6032
fichier_creds="/etc/centreon/proxysql_credentials.cnf"
creds_explicite=0
groupes=""
latence_warning=""
latence_critical=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse de ProxySQL ou chemin du socket d'administration (premier argument)
  -p  Port de l'interface d'administration (défaut 6032)
  -C  Fichier d'identifiants au format my.cnf (défaut /etc/centreon/proxysql_credentials.cnf)
  -g  Groupes d'hôtes à contrôler, séparés par des virgules (défaut : tous)
  -l  Latence de ping avant WARNING, en ms (défaut : pas d'alerte)
  -L  Latence de ping avant CRITICAL, en ms (défaut : pas d'alerte)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:g:l:L:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        g) groupes="$OPTARG" ;;
        l) latence_warning="$OPTARG" ;;
        L) latence_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))
[[ -n "$groupes" && ! "$groupes" =~ ^[0-9]+(,[0-9]+)*$ ]] && { echo "UNKNOWN - Groupes d'hôtes invalides : ${groupes} (numéros séparés par des virgules)"; exit $UNKNOWN; }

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

moteur="ProxySQL"
prefixe="ProxySQL ${hote}${port_affiche}"
filtre=""
[[ -n "$groupes" ]] && filtre="WHERE s.hostgroup_id IN (${groupes})"

# Un serveur par ligne : groupe, hôte:port, statut, erreurs de connexion
# cumulées, latence du dernier ping en µs. La liste part de la configuration
# déclarée (mysql_servers) : un serveur OFFLINE_HARD disparaît de
# runtime_mysql_servers, et un groupe entièrement coupé n'y figurerait plus.
sql="SELECT s.hostgroup_id, s.hostname || ':' || s.port,
            IFNULL((SELECT r.status FROM runtime_mysql_servers r WHERE r.hostgroup_id = s.hostgroup_id AND r.hostname = s.hostname AND r.port = s.port), 'OFFLINE_HARD'),
            IFNULL((SELECT p.ConnERR FROM stats_mysql_connection_pool p WHERE p.hostgroup = s.hostgroup_id AND p.srv_host = s.hostname AND p.srv_port = s.port), 0),
            IFNULL((SELECT p.Latency_us FROM stats_mysql_connection_pool p WHERE p.hostgroup = s.hostgroup_id AND p.srv_host = s.hostname AND p.srv_port = s.port), 0)
       FROM mysql_servers s ${filtre}
      ORDER BY 1, 2"
resultat=$(requete "$sql") || echec_connexion "$resultat"
[[ -z "$resultat" ]] && { echo "UNKNOWN - ${prefixe} : aucun serveur MySQL déclaré${groupes:+ dans les groupes ${groupes}}"; exit $UNKNOWN; }

nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_proxysql_$(id -u)_${nom_hote%_}_${port}.etat"
lire_et_enregistrer_etat "$(awk -F '\t' '{ printf "%s/%s=%s ", $1, $2, $4 }' <<< "$resultat")"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

declare -A en_ligne_groupe
nb_serveurs=0
nb_en_ligne=0
latence_max=0
retraits=()
while IFS=$'\t' read -r groupe serveur statut erreurs latence; do
    [[ -z "$groupe" ]] && continue
    nb_serveurs=$((nb_serveurs + 1))
    en_ligne_groupe[$groupe]=${en_ligne_groupe[$groupe]:-0}
    case $statut in
        ONLINE)
            nb_en_ligne=$((nb_en_ligne + 1))
            en_ligne_groupe[$groupe]=$((en_ligne_groupe[$groupe] + 1))
            ms=$((latence / 1000))
            (( ms > latence_max )) && latence_max=$ms
            if [[ -n "$latence_critical" ]] && (( ms >= latence_critical )); then
                signaler $CRITICAL "${serveur} (groupe ${groupe}) répond en ${ms} ms"
            elif [[ -n "$latence_warning" ]] && (( ms >= latence_warning )); then
                signaler $WARNING "${serveur} (groupe ${groupe}) répond en ${ms} ms"
            fi
            ;;
        OFFLINE_SOFT) retraits+=("${serveur} (groupe ${groupe})") ;;
        *) signaler $WARNING "${serveur} (groupe ${groupe}) ${statut}" ;;
    esac
    precedent=$(grep -o "\(^\| \)${groupe}/${serveur}=[0-9]*" <<< " ${etat_precedent}" | head -1 | cut -d= -f2)
    [[ -n "$precedent" ]] && (( erreurs > precedent )) && signaler $WARNING "${serveur} (groupe ${groupe}) : $((erreurs - precedent)) erreur(s) de connexion depuis le contrôle précédent"
done <<< "$resultat"

for groupe in $(printf '%s\n' "${!en_ligne_groupe[@]}" | sort -n); do
    (( en_ligne_groupe[$groupe] == 0 )) && signaler $CRITICAL "groupe d'hôtes ${groupe} sans aucun serveur disponible"
done

perfdata="'serveurs_en_ligne'=${nb_en_ligne};;;0;${nb_serveurs} 'latence_max'=${latence_max}ms;${latence_warning};${latence_critical};0"
texte_ok="${nb_en_ligne}/${nb_serveurs} serveur(s) en ligne dans ${#en_ligne_groupe[@]} groupe(s), latence maximale ${latence_max} ms"
(( ${#retraits[@]} > 0 )) && texte_ok+=", retrait volontaire : ${retraits[*]}"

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
