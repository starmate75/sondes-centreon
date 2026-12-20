#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_derive_metrique.sh
# Description : Détection de dérive lente (change point) sur une métrique
#               Centreon : compare la moyenne des R derniers jours à une
#               référence des J jours précédents (référence EXCLUANT la période
#               récente), alerte sur l'écart relatif en %. Détecte ce qu'aucun
#               seuil fixe ne voit : débit qui s'effrite, fuite mémoire,
#               temps de réponse qui glisse. 3e sonde AIOps du socle commun
#               (check_predictif_metrique, check_anomalie_metrique).
#               S'exécute sur le serveur central (accès MariaDB via conf.pm).
# Date        : 2026-10-21
# Version     : 1.3
# Usage       : ./check_derive_metrique.sh -H <hôte> -S <service> -M <métrique>
#               [-r <jours_récents>] [-j <jours_référence>] [-w <pct>] [-c <pct>]
#               [-d <deux|haut|bas>] [-n <min_points>] [-D <AAAA-MM-JJ>]
#               [-f <chemin_conf.pm>]
# Exemple     : ./check_derive_metrique.sh -H Internet -S Debit \
#                 -M debit_descendant -d bas -w 15 -c 25
# Référence   : -D fixe la date de remise à zéro du régime nominal. Un changement
#               volontaire (dimensionnement, ajout de service, nouveau matériel)
#               déplace le palier d'un coup : sans cette date, la sonde compare
#               l'après à l'avant et crie pendant tout le temps que la fenêtre
#               de référence met à se purger. Rien d'antérieur n'est lu.
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Locale neutre pour les calculs flottants (séparateur décimal = point)
export LC_ALL=C

hote=""
service=""
metrique=""
jours_recents=7
jours_reference=30
seuil_warning=15
seuil_critical=25
direction="deux"
min_points=5
date_reference=""
fichier_conf="/etc/centreon/conf.pm"

usage() {
    echo "Usage: $(basename "$0") -H <hôte> -S <service> -M <métrique> [-r jours_recents] [-j jours_reference] [-w pct] [-c pct] [-d deux|haut|bas] [-n min_points] [-D AAAA-MM-JJ] [-f conf.pm]"
    exit $UNKNOWN
}

while getopts "H:S:M:r:j:w:c:d:n:D:f:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        S) service="$OPTARG" ;;
        M) metrique="$OPTARG" ;;
        r) jours_recents="$OPTARG" ;;
        j) jours_reference="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) direction="$OPTARG" ;;
        n) min_points="$OPTARG" ;;
        D) date_reference="$OPTARG" ;;
        f) fichier_conf="$OPTARG" ;;
        h|*) usage ;;
    esac
done

[[ -z "$hote"     ]] && { echo "UNKNOWN - Hôte manquant (-H)";      exit $UNKNOWN; }
[[ -z "$service"  ]] && { echo "UNKNOWN - Service manquant (-S)";   exit $UNKNOWN; }
[[ -z "$metrique" ]] && { echo "UNKNOWN - Métrique manquante (-M)"; exit $UNKNOWN; }
[[ "$direction" != "deux" && "$direction" != "haut" && "$direction" != "bas" ]] && { echo "UNKNOWN - Direction invalide (-d deux|haut|bas)"; exit $UNKNOWN; }

# Une macro Centreon laissée vide arrive ici comme chaîne vide : pas de plancher.
# « aucune » déclare explicitement qu'on lit tout l'historique disponible.
[[ "$date_reference" == "aucune" ]] && date_reference=""
clause_plancher=""
if [[ -n "$date_reference" ]]; then
    [[ ! "$date_reference" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && { echo "UNKNOWN - Date de référence invalide (-D AAAA-MM-JJ)"; exit $UNKNOWN; }
    date -d "$date_reference" +%s >/dev/null 2>&1 || { echo "UNKNOWN - Date de référence inexistante : ${date_reference}"; exit $UNKNOWN; }
    clause_plancher=" AND ctime >= UNIX_TIMESTAMP('${date_reference} 00:00:00')"
fi
[[ ! -r "$fichier_conf" ]] && { echo "UNKNOWN - Fichier $fichier_conf illisible"; exit $UNKNOWN; }

# --- Lecture des identifiants MariaDB dans conf.pm (jamais de mdp en dur) ---
# Extrait la valeur d'une variable Perl ($var = "x"; ou $var = 'x';)
lire_conf() {
    sed -n "s/^\\\$$1[[:space:]]*=[[:space:]]*[\"']\(.*\)[\"'][[:space:]]*;.*/\1/p" "$fichier_conf" | head -1
}
bdd_user=$(lire_conf mysql_user)
bdd_pass=$(lire_conf mysql_passwd)
bdd_hote=$(lire_conf mysql_host)
bdd_base=$(lire_conf mysql_database_ods)
[[ -z "$bdd_hote" ]] && bdd_hote="localhost"
[[ -z "$bdd_base" ]] && bdd_base="centreon_storage"
[[ -z "$bdd_user" || -z "$bdd_pass" ]] && { echo "UNKNOWN - Identifiants MariaDB introuvables dans $fichier_conf"; exit $UNKNOWN; }

# db_host peut contenir le port (ex. 127.0.0.1:3306)
bdd_port="3306"
if [[ "$bdd_hote" == *:* ]]; then
    bdd_port="${bdd_hote##*:}"
    bdd_hote="${bdd_hote%%:*}"
fi

# Fichier d'options temporaire : le mot de passe n'apparaît jamais dans 'ps'
fichier_options=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
drapeau_delai="${fichier_options}.delai"
trap 'rm -f "$fichier_options" "$drapeau_delai"' EXIT
chmod 600 "$fichier_options"
printf '[client]\nuser=%s\npassword=%s\nhost=%s\nport=%s\n' "$bdd_user" "$bdd_pass" "$bdd_hote" "$bdd_port" > "$fichier_options"

# Plafond de temps SQL : sous contention de data_bin, une requête peut dépasser
# service_check_timeout (60 s) et se faire tuer par le moteur — sans message.
# On rend la main avant, avec un état explicite.
readonly DELAI_SQL=45

# Exécute une requête SQL et renvoie le résultat brut (tabulations)
# Pose le drapeau de délai si le plafond est atteint (visible depuis un sous-shell)
requete_sql() {
    timeout "$DELAI_SQL" mariadb --defaults-extra-file="$fichier_options" -N -B \
        --init-command="SET SESSION max_statement_time=${DELAI_SQL}" "$bdd_base" -e "$1" 2>/dev/null
    [[ $? -eq 124 ]] && : > "$drapeau_delai"
    return 0
}

# Sort en UNKNOWN si la requête précédente a atteint le plafond de temps
verifier_delai_sql() {
    [[ -f "$drapeau_delai" ]] && {
        echo "UNKNOWN - Délai SQL dépassé (${DELAI_SQL}s) : centreon_storage sous contention"
        exit $UNKNOWN
    }
    return 0
}

# --- Résolution de la métrique ---
echap_hote=${hote//\'/\'\'}
echap_service=${service//\'/\'\'}
echap_metrique=${metrique//\'/\'\'}
ligne_metrique=$(requete_sql "SELECT m.metric_id, IFNULL(m.unit_name,'') FROM index_data i JOIN metrics m ON m.index_id=i.id WHERE i.host_name='${echap_hote}' AND i.service_description='${echap_service}' AND m.metric_name='${echap_metrique}' LIMIT 1;")
verifier_delai_sql
[[ -z "$ligne_metrique" ]] && { echo "UNKNOWN - Métrique introuvable : ${hote}/${service}/${metrique}"; exit $UNKNOWN; }

metric_id=$(echo "$ligne_metrique" | cut -f1)
unite=$(echo "$ligne_metrique" | cut -f2)

# --- Moyennes : période récente vs référence (référence = J jours AVANT la période récente) ---
stats=$(requete_sql "
    SELECT
      (SELECT COUNT(*)          FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL${clause_plancher} AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL ${jours_recents} DAY)),
      (SELECT IFNULL(AVG(value),0) FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL${clause_plancher} AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL ${jours_recents} DAY)),
      (SELECT COUNT(*)          FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL${clause_plancher} AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL $((jours_recents + jours_reference)) DAY) AND ctime < UNIX_TIMESTAMP(NOW() - INTERVAL ${jours_recents} DAY)),
      (SELECT IFNULL(AVG(value),0) FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL${clause_plancher} AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL $((jours_recents + jours_reference)) DAY) AND ctime < UNIX_TIMESTAMP(NOW() - INTERVAL ${jours_recents} DAY));")

verifier_delai_sql
nb_recent=$(echo "$stats" | cut -f1)
moy_recente=$(echo "$stats" | cut -f2)
nb_reference=$(echo "$stats" | cut -f3)
moy_reference=$(echo "$stats" | cut -f4)

if [[ "${nb_recent:-0}" -lt "$min_points" || "${nb_reference:-0}" -lt "$min_points" ]]; then
    echo "UNKNOWN - Historique insuffisant (récent: ${nb_recent:-0}, référence: ${nb_reference:-0}, minimum: ${min_points})"
    exit $UNKNOWN
fi

reference_nulle=$(awk -v m="$moy_reference" 'BEGIN {print (m == 0) ? 1 : 0}')
[[ "$reference_nulle" -eq 1 ]] && { echo "UNKNOWN - Moyenne de référence nulle : dérive relative incalculable"; exit $UNKNOWN; }

# --- Dérive relative en % ---
derive_pct=$(awk -v r="$moy_recente" -v f="$moy_reference" 'BEGIN {
    m = (f < 0) ? -f : f;
    printf "%.1f", 100 * (r - f) / m;
}')

# Dérive retenue selon la direction surveillée (bas = baisses seulement,
# haut = hausses seulement, deux = valeur absolue)
derive_retenue=$(awk -v d="$derive_pct" -v dir="$direction" 'BEGIN {
    if (dir == "haut")     print (d > 0) ?  d : 0;
    else if (dir == "bas") print (d < 0) ? -d : 0;
    else                   print (d < 0) ? -d : d;
}')

# Affichage lisible des grandes valeurs (Go, M, k) — pour le message seulement
humaniser() {
    awk -v v="$1" -v u="$2" 'BEGIN {
        a = (v < 0) ? -v : v;
        if      (a >= 1e9) printf "%.2f G%s", v/1e9, u;
        else if (a >= 1e6) printf "%.2f M%s", v/1e6, u;
        else if (a >= 1e3) printf "%.2f k%s", v/1e3, u;
        else               printf "%.2f %s",  v, u;
    }'
}

# --- Statut ---
libelle="${hote}/${service}/${metrique}"
signe=$(awk -v d="$derive_pct" 'BEGIN {print (d >= 0) ? "+" : ""}')
resume="dérive ${signe}${derive_pct}% (récent ${jours_recents}j : $(humaniser "$moy_recente" "$unite") vs référence ${jours_reference}j : $(humaniser "$moy_reference" "$unite"))"
[[ -n "$date_reference" ]] && resume="${resume} [référence depuis le ${date_reference}]"
perfdata="'derive_pct'=${derive_pct}%;${seuil_warning};${seuil_critical};; 'moyenne_recente'=${moy_recente}${unite};;;; 'moyenne_reference'=${moy_reference}${unite};;;;"

est_critique=$(awk -v d="$derive_retenue" -v s="$seuil_critical" 'BEGIN {print (d >= s) ? 1 : 0}')
est_warning=$(awk -v d="$derive_retenue" -v s="$seuil_warning" 'BEGIN {print (d >= s) ? 1 : 0}')

if [[ "$est_critique" -eq 1 ]]; then
    echo "CRITICAL - ${libelle} : ${resume} | $perfdata"
    exit $CRITICAL
elif [[ "$est_warning" -eq 1 ]]; then
    echo "WARNING - ${libelle} : ${resume} | $perfdata"
    exit $WARNING
else
    echo "OK - ${libelle} : ${resume} | $perfdata"
    exit $OK
fi
