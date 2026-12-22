#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_replication_logique.sh
# Description : Supervise les abonnements de réplication logique côté
#               abonné PostgreSQL : abonnement désactivé, worker d'application
#               arrêté, silence du publicateur, erreurs d'application et
#               tables bloquées en synchronisation initiale
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_replication_logique.sh <hote> [-p <port>]
#               [-d <base>] [-C <credentials>] [-s <abonnement>] [-w <s>]
#               [-c <s>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une réplication logique en panne ne casse rien côté abonné : les tables
# cessent simplement de recevoir les changements. Les causes courantes sont
# un conflit (clé déjà présente, table absente, colonne ajoutée d'un seul
# côté) qui fait échouer l'application en boucle, un abonnement désactivé
# après une erreur (disable_on_error) ou à la main, et une coupure réseau.
# Côté publicateur, le slot de l'abonnement retient alors les WAL
# (check_bdd_postgres_slots_retention.sh) : les deux sondes se complètent.
#
# Contrôles par abonnement :
#   - abonnement désactivé                                → CRITICAL
#   - abonnement actif sans worker d'application          → CRITICAL
#   - dernier message du publicateur il y a ≥ -w / -c s   → WARNING / CRITICAL
#     (défaut 300 / 900 ; le publicateur envoie un keepalive au moins toutes
#     les wal_sender_timeout / 2 même sans changement, un silence est donc
#     une coupure)
#   - erreurs d'application ou de synchronisation depuis
#     le contrôle précédent (PostgreSQL 15 et plus)       → WARNING
#   - tables pas encore à l'état « prête »                → indiqué dans la sortie
# Aucun abonnement → UNKNOWN (sonde posée sur le mauvais serveur).
#
# Rôle requis : pg_monitor (pg_subscription est réservé aux superutilisateurs
# sur certaines colonnes : la sonde n'en lit que les colonnes publiques).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les abonnements de la base appli :
#   ./check_bdd_postgres_replication_logique.sh /var/run/postgresql -d appli
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_replication_logique.sh $HOSTADDRESS$ -d appli
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=5432
base="postgres"
fichier_creds="/etc/centreon/postgres_credentials.conf"
creds_explicite=0
abonnement=""
seuil_warning=300
seuil_critical=900
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur abonné, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base qui porte les abonnements (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -s  Ne contrôler que cet abonnement (défaut : tous ceux de la base)
  -w  Silence du publicateur avant WARNING, en secondes (défaut 300)
  -c  Silence du publicateur avant CRITICAL, en secondes (défaut 900)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:C:s:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        s) abonnement="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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

# Lit le relevé précédent (« horodatage valeur… ») puis enregistre le relevé
# courant ; les compteurs PostgreSQL sont cumulés depuis le démarrage ou la
# dernière remise à zéro, seul l'écart entre deux contrôles a un sens
lire_et_enregistrer_etat() {
    etat_precedent=""
    [[ -r "$fichier_etat" ]] && etat_precedent=$(head -1 "$fichier_etat")
    printf '%s\n' "$1" > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}

version=$(requete "$base" "SHOW server_version_num") || echec_connexion "$version"
erreurs_sql="0"
(( version >= 150000 )) && erreurs_sql="COALESCE((SELECT apply_error_count + sync_error_count FROM pg_stat_subscription_stats x WHERE x.subid = s.oid), 0)"
filtre=""
[[ -n "$abonnement" ]] && filtre="AND s.subname = '${abonnement//\'/\'\'}'"

sql="
SELECT s.subname, s.subenabled,
       (SELECT count(*) FROM pg_stat_subscription w WHERE w.subid = s.oid AND w.relid IS NULL AND w.pid IS NOT NULL),
       COALESCE((SELECT extract(epoch FROM now() - max(w.last_msg_receipt_time))::bigint FROM pg_stat_subscription w WHERE w.subid = s.oid), -1),
       ${erreurs_sql},
       (SELECT count(*) FROM pg_subscription_rel r WHERE r.srsubid = s.oid AND r.srsubstate <> 'r')
  FROM pg_subscription s
 WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) ${filtre}
 ORDER BY 1"
resultat=$(requete "$base" "$sql") || echec_connexion "$resultat"

prefixe="PostgreSQL ${hote}:${port}/${base}"
if [[ -z "$resultat" ]]; then
    if [[ -n "$abonnement" ]]; then
        echo "CRITICAL - ${prefixe} : abonnement ${abonnement} introuvable"
        exit $CRITICAL
    fi
    echo "UNKNOWN - ${prefixe} : aucun abonnement de réplication logique dans cette base"
    exit $UNKNOWN
fi

nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_postgres_replication_logique_$(id -u)_${nom_hote%_}_${port}_${base}.etat"
releve=$(awk -F "$SEP" '{ printf "%s=%s ", $1, $5 }' <<< "$resultat")
lire_et_enregistrer_etat "$releve"

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

nb=0
silence_max=0
en_synchro=0
while IFS="$SEP" read -r nom actif workers silence erreurs tables; do
    [[ -z "$nom" ]] && continue
    nb=$((nb + 1))
    en_synchro=$((en_synchro + tables))
    if [[ "$actif" != "t" ]]; then
        signaler $CRITICAL "abonnement ${nom} désactivé"
        continue
    fi
    (( workers == 0 )) && signaler $CRITICAL "abonnement ${nom} sans worker d'application (connexion au publicateur impossible ou erreur en boucle)"
    if (( silence >= 0 )); then
        (( silence > silence_max )) && silence_max=$silence
        if (( silence >= seuil_critical )); then
            signaler $CRITICAL "abonnement ${nom} : rien reçu du publicateur depuis ${silence} s"
        elif (( silence >= seuil_warning )); then
            signaler $WARNING "abonnement ${nom} : rien reçu du publicateur depuis ${silence} s"
        fi
    fi
    precedent=$(grep -o "\(^\| \)${nom}=[0-9]*" <<< " ${etat_precedent}" | head -1 | cut -d= -f2)
    if [[ -n "$precedent" ]] && (( erreurs > precedent )); then
        signaler $WARNING "abonnement ${nom} : $((erreurs - precedent)) erreur(s) d'application depuis le dernier contrôle (journaux de l'abonné)"
    fi
done <<< "$resultat"

perfdata="'abonnements'=${nb};;;0 'silence_max'=${silence_max}s;${seuil_warning};${seuil_critical};0 'tables_en_synchro'=${en_synchro};;;0"
texte_ok="${nb} abonnement(s) actif(s), dernier message du publicateur il y a ${silence_max} s au plus"
(( en_synchro > 0 )) && texte_ok+=", ${en_synchro} table(s) en synchronisation initiale"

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
