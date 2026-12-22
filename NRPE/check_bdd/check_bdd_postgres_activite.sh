#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_postgres_activite.sh
# Description : Mesure l'activité d'une instance PostgreSQL entre deux
#               contrôles : taux de succès du cache, interblocages, conflits
#               de réplication, annulations de transactions, fichiers
#               temporaires et débit de transactions
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_bdd_postgres_activite.sh <hote> [-p <port>] [-d <base>]
#               [-C <credentials>] [-w <%>] [-c <%>] [-l <blocs>]
#               [-x <interblocages>] [-X <interblocages>] [-T <Mo/min>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les compteurs de pg_stat_database sont cumulés depuis le démarrage : un
# taux de succès du cache calculé dessus reste à 99,9 % pendant des mois même
# quand l'instance s'effondre depuis une heure. La sonde garde le relevé
# précédent dans un fichier d'état et ne juge que l'écart entre deux
# contrôles. Le premier passage enregistre la référence et sort en OK.
#
# Contrôles sur l'intervalle (toutes bases confondues) :
#   - taux de succès du cache < -w / -c %          (défaut 90 / 80) ;
#     ignoré sous -l blocs lus (défaut 10000) : une instance au repos qui lit
#     trois blocs sur disque n'a pas un « mauvais cache » ;
#   - interblocages ≥ -x / -X                       (défaut 1 / 10) ;
#   - fichiers temporaires > -T Mo par minute       (désactivé par défaut,
#     dépend trop de la charge ; la perfdata suffit à repérer un work_mem
#     trop bas) ;
#   - conflits de réplication (standby)             → WARNING.
# Remise à zéro des statistiques (pg_stat_reset) ou redémarrage entre deux
# contrôles : compteurs plus bas qu'avant, la référence est reprise.
#
# Rôle requis : pg_monitor (ou tout compte : pg_stat_database est public).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/postgres_credentials.conf ;
# absent = identité courante, ~/.pgpass ou authentification peer) :
#   PGUSER="supervision"
#   PGPASSWORD="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle local :
#   ./check_bdd_postgres_activite.sh /var/run/postgresql
#
#   Alerte aussi sur plus de 500 Mo de fichiers temporaires par minute :
#   ./check_bdd_postgres_activite.sh 10.32.72.219 -T 500
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_postgres_activite.sh $HOSTADDRESS$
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
seuil_warning=90
seuil_critical=80
lectures_min=10000
interblocages_warning=1
interblocages_critical=10
temp_max=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <hote> [options]

  <hote>  Adresse du serveur, localhost, ou répertoire du socket Unix (premier argument)
  -p  Port (défaut 5432)
  -d  Base de connexion (défaut postgres)
  -C  Fichier d'identifiants PGUSER / PGPASSWORD (défaut /etc/centreon/postgres_credentials.conf)
  -w  Taux de succès du cache sous lequel passer en WARNING, en % (défaut 90)
  -c  Taux de succès du cache sous lequel passer en CRITICAL, en % (défaut 80)
  -l  Blocs demandés sur l'intervalle en dessous desquels le cache n'est pas jugé (défaut 10000)
  -x  Interblocages sur l'intervalle avant WARNING (défaut 1)
  -X  Interblocages sur l'intervalle avant CRITICAL (défaut 10)
  -T  Fichiers temporaires avant WARNING, en Mo par minute (défaut : pas d'alerte)
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:C:w:c:l:x:X:T:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) base="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) lectures_min="$OPTARG" ;;
        x) interblocages_warning="$OPTARG" ;;
        X) interblocages_critical="$OPTARG" ;;
        T) temp_max="$OPTARG" ;;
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

sql="SELECT extract(epoch FROM now())::bigint, sum(blks_hit)::bigint, sum(blks_read)::bigint, sum(deadlocks)::bigint,
            sum(conflicts)::bigint, sum(temp_bytes)::bigint, sum(xact_commit)::bigint, sum(xact_rollback)::bigint
       FROM pg_stat_database"
resultat=$(requete "$base" "$sql") || echec_connexion "$resultat"
[[ -n "$resultat" ]] || { echo "UNKNOWN - PostgreSQL ${hote}:${port} : réponse vide"; exit $UNKNOWN; }
IFS="$SEP" read -r maintenant hits lectures interblocages conflits temp commits annulations <<< "$resultat"

nom_hote=$(tr -c 'A-Za-z0-9._-' '_' <<< "$hote")
fichier_etat="/var/tmp/check_bdd_postgres_activite_$(id -u)_${nom_hote%_}_${port}.etat"
lire_et_enregistrer_etat "${maintenant} ${hits} ${lectures} ${interblocages} ${conflits} ${temp} ${commits} ${annulations}"

prefixe="PostgreSQL ${hote}:${port}"
read -r t0 hits0 lectures0 interblocages0 conflits0 temp0 commits0 annulations0 <<< "$etat_precedent"
if [[ -z "${annulations0:-}" ]] || (( maintenant <= t0 || hits < hits0 || commits < commits0 )); then
    echo "OK - ${prefixe} : référence des compteurs enregistrée, mesure au prochain contrôle"
    exit $OK
fi

duree=$((maintenant - t0))
d_hits=$((hits - hits0)); d_lectures=$((lectures - lectures0))
d_interblocages=$((interblocages - interblocages0)); d_conflits=$((conflits - conflits0))
d_temp=$((temp - temp0)); d_commits=$((commits - commits0)); d_annulations=$((annulations - annulations0))
demandes=$((d_hits + d_lectures))
texte_duree="$((duree / 60)) min"
(( duree < 120 )) && texte_duree="${duree} s"

taux_cache=$(LC_ALL=C awk -v h="$d_hits" -v d="$demandes" 'BEGIN { if (d > 0) printf "%.2f", h * 100 / d; else print "100.00" }')
temp_min=$(LC_ALL=C awk -v o="$d_temp" -v s="$duree" 'BEGIN { printf "%.1f", o / 1048576 * 60 / s }')
tps=$(LC_ALL=C awk -v c="$d_commits" -v a="$d_annulations" -v s="$duree" 'BEGIN { printf "%.1f", (c + a) / s }')
taux_annulation=$(LC_ALL=C awk -v c="$d_commits" -v a="$d_annulations" 'BEGIN { if (c + a > 0) printf "%.1f", a * 100 / (c + a); else print "0.0" }')

# Vrai si le décimal $1 est strictement inférieur à $2
inferieur() {
    LC_ALL=C awk -v v="$1" -v s="$2" 'BEGIN { exit !(v < s) }'
}

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

if (( demandes >= lectures_min )); then
    if inferieur "$taux_cache" "$seuil_critical"; then
        signaler $CRITICAL "succès du cache ${taux_cache} % (${d_lectures} blocs lus sur disque)"
    elif inferieur "$taux_cache" "$seuil_warning"; then
        signaler $WARNING "succès du cache ${taux_cache} % (${d_lectures} blocs lus sur disque)"
    fi
fi
if (( d_interblocages >= interblocages_critical )); then
    signaler $CRITICAL "${d_interblocages} interblocage(s) en ${texte_duree}"
elif (( d_interblocages >= interblocages_warning )); then
    signaler $WARNING "${d_interblocages} interblocage(s) en ${texte_duree}"
fi
(( d_conflits > 0 )) && signaler $WARNING "${d_conflits} requête(s) annulée(s) par conflit de réplication"
if [[ -n "$temp_max" ]] && ! inferieur "$temp_min" "$temp_max"; then
    signaler $WARNING "fichiers temporaires ${temp_min} Mo/min (work_mem trop bas ?)"
fi

perfdata="'cache'=${taux_cache}%;${seuil_warning}:;${seuil_critical}:;0;100 'interblocages'=${d_interblocages};${interblocages_warning};${interblocages_critical};0 'conflits'=${d_conflits};;;0 'temporaires'=${temp_min}MB;${temp_max};;0 'transactions'=${tps};;;0 'annulations'=${taux_annulation}%;;;0;100"
texte_ok="sur ${texte_duree} : cache ${taux_cache} %, ${tps} transactions/s (${taux_annulation} % annulées), ${d_interblocages} interblocage(s), ${temp_min} Mo/min de fichiers temporaires"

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
