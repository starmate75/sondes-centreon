#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_checkpoints.sh
# Description : Juge le dimensionnement des checkpoints PostgreSQL entre deux
#               contrôles : part des checkpoints forcés par le volume de WAL
#               (max_wal_size trop petit), fréquence des checkpoints et
#               écritures faites par les processus clients
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_checkpoints.sh <hote> [-p <port>]
#               [-d <base>] [-C <credentials>] [-w <%>] [-c <%>]
#               [-n <checkpoints>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un checkpoint écrit sur disque toutes les pages modifiées. PostgreSQL en
# déclenche un toutes les checkpoint_timeout (5 min par défaut) ou dès que
# max_wal_size de journaux a été écrit. Si la plupart des checkpoints sont
# « demandés » (par le volume de WAL) plutôt que « planifiés », max_wal_size
# est trop petit pour la charge : les checkpoints s'enchaînent, chaque page
# modifiée est réécrite en entier dans le WAL après chacun (full_page_writes),
# et les écritures disque et le volume de WAL explosent. Le message
# « checkpoints are occurring too frequently » dans les journaux en est le
# symptôme ; la sonde le chiffre.
#
# Le jugement porte sur l'intervalle depuis le contrôle précédent (fichier
# d'état), à partir de -n checkpoints (défaut 3) pour ne pas conclure sur un
# seul. Défaut : WARNING à 30 %, CRITICAL à 60 % de checkpoints demandés.
# PostgreSQL 17 a déplacé ces compteurs dans pg_stat_checkpointer ; les deux
# vues sont gérées.
#
# Rôle requis : pg_monitor (ou tout compte : ces vues sont publiques).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local, toutes les heures :
#   ./check_bdd_postgres_checkpoints.sh /var/run/postgresql
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_checkpoints.sh $HOSTADDRESS$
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
seuil_warning=30
seuil_critical=60
minimum=3
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Part de checkpoints demandés avant WARNING, en % (défaut 30)
  -c  Part de checkpoints demandés avant CRITICAL, en % (défaut 60)
  -n  Nombre minimal de checkpoints sur l'intervalle pour juger (défaut 3)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:C:w:c:n:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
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
if (( version >= 170000 )); then
    sql="SELECT extract(epoch FROM now())::bigint, c.num_timed, c.num_requested, c.buffers_written, 0, current_setting('max_wal_size'), current_setting('checkpoint_timeout')
           FROM pg_stat_checkpointer c"
else
    sql="SELECT extract(epoch FROM now())::bigint, b.checkpoints_timed, b.checkpoints_req, b.buffers_checkpoint, b.buffers_backend_fsync, current_setting('max_wal_size'), current_setting('checkpoint_timeout')
           FROM pg_stat_bgwriter b"
fi
resultat=$(requete "$base" "$sql") || echec_connexion "$resultat"
[[ -n "$resultat" ]] || { echo "UNKNOWN - PostgreSQL ${hote}:${port} : réponse vide"; exit $UNKNOWN; }
IFS="$SEP" read -r maintenant planifies demandes tampons fsync_clients max_wal timeout_cp <<< "$resultat"

nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_postgres_checkpoints_$(id -u)_${nom_hote%_}_${port}.etat"
lire_et_enregistrer_etat "${maintenant} ${planifies} ${demandes} ${tampons} ${fsync_clients}"

prefixe="PostgreSQL ${hote}:${port}"
read -r t0 planifies0 demandes0 tampons0 fsync0 <<< "$etat_precedent"
if [[ -z "${fsync0:-}" ]] || (( maintenant <= t0 || planifies < planifies0 || demandes < demandes0 )); then
    echo "OK - ${prefixe} : référence des compteurs enregistrée (max_wal_size ${max_wal}, checkpoint_timeout ${timeout_cp}), mesure au prochain contrôle"
    exit $OK
fi

duree=$((maintenant - t0))
d_planifies=$((planifies - planifies0)); d_demandes=$((demandes - demandes0))
d_tampons=$((tampons - tampons0)); d_fsync=$((fsync_clients - fsync0))
total=$((d_planifies + d_demandes))
texte_duree="$((duree / 60)) min"
(( duree < 120 )) && texte_duree="${duree} s"
part=0
(( total > 0 )) && part=$((d_demandes * 100 / total))
par_heure=$(LC_ALL=C awk -v n="$total" -v s="$duree" 'BEGIN { printf "%.1f", n * 3600 / s }')

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

if (( total >= minimum )); then
    if (( part >= seuil_critical )); then
        signaler $CRITICAL "${part} % des checkpoints forcés par le volume de WAL (${d_demandes}/${total}), augmenter max_wal_size (${max_wal})"
    elif (( part >= seuil_warning )); then
        signaler $WARNING "${part} % des checkpoints forcés par le volume de WAL (${d_demandes}/${total}), max_wal_size ${max_wal} à revoir"
    fi
fi
(( d_fsync > 0 )) && signaler $WARNING "${d_fsync} fsync faits par les processus clients (file du checkpointer saturée)"

perfdata="'demandes'=${part}%;${seuil_warning};${seuil_critical};0;100 'checkpoints_heure'=${par_heure};;;0 'tampons_ecrits'=${d_tampons};;;0"
texte_ok="sur ${texte_duree} : ${total} checkpoint(s) dont ${d_demandes} forcé(s) (${part} %), ${par_heure} par heure (max_wal_size ${max_wal})"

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
