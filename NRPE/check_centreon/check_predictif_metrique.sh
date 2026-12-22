#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_predictif_metrique.sh
# Description : Prédit la saturation d'une métrique Centreon (disque, BDD, ...)
#               par régression linéaire sur l'historique centreon_storage
#               (table data_bin). Dérivée de check_predictif_disque.sh : même
#               principe, mais exploite l'historique déjà présent en base au
#               lieu de constituer un cache local (résultat immédiat).
#               S'exécute sur le serveur central (accès MariaDB via conf.pm).
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_predictif_metrique.sh -H <hôte> -S <service> -M <métrique>
#               [-j <jours_histo>] [-w <jours_warning>] [-c <jours_critical>]
#               [-m <max_en_Go>] [-f <chemin_conf.pm>]
# Exemple     : ./check_predictif_metrique.sh -H Centreon -S Disk-Global \
#                 -M used_/ -j 30 -w 30 -c 7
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
jours_histo=30
seuil_warning=30
seuil_critical=7
max_go=""
fichier_conf="/etc/centreon/conf.pm"

usage() {
    echo "Usage: $(basename "$0") -H <hôte> -S <service> -M <métrique> [-j jours_histo] [-w jours_warning] [-c jours_critical] [-m max_Go] [-f conf.pm]"
    exit $UNKNOWN
}

while getopts "H:S:M:j:w:c:m:f:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        S) service="$OPTARG" ;;
        M) metrique="$OPTARG" ;;
        j) jours_histo="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) max_go="$OPTARG" ;;
        f) fichier_conf="$OPTARG" ;;
        h|*) usage ;;
    esac
done

[[ -z "$hote"     ]] && { echo "UNKNOWN - Hôte manquant (-H)";     exit $UNKNOWN; }
[[ -z "$service"  ]] && { echo "UNKNOWN - Service manquant (-S)";  exit $UNKNOWN; }
[[ -z "$metrique" ]] && { echo "UNKNOWN - Métrique manquante (-M)"; exit $UNKNOWN; }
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

# --- Résolution de la métrique (id, max connu, unité) ---
echap_hote=${hote//\'/\'\'}
echap_service=${service//\'/\'\'}
echap_metrique=${metrique//\'/\'\'}
ligne_metrique=$(requete_sql "SELECT m.metric_id, IFNULL(m.max,0), IFNULL(m.unit_name,'') FROM index_data i JOIN metrics m ON m.index_id=i.id WHERE i.host_name='${echap_hote}' AND i.service_description='${echap_service}' AND m.metric_name='${echap_metrique}' LIMIT 1;")
verifier_delai_sql
[[ -z "$ligne_metrique" ]] && { echo "UNKNOWN - Métrique introuvable : ${hote}/${service}/${metrique}"; exit $UNKNOWN; }

metric_id=$(echo "$ligne_metrique" | cut -f1)
max_bdd=$(echo "$ligne_metrique" | cut -f2)
unite=$(echo "$ligne_metrique" | cut -f3)

# Maximum de référence : -m (en Go) prioritaire, sinon metrics.max
if [[ -n "$max_go" ]]; then
    valeur_max=$(awk "BEGIN {printf \"%.0f\", $max_go * 1073741824}")
else
    valeur_max=$max_bdd
fi
est_sature=$(awk "BEGIN {print ($valeur_max > 0) ? 0 : 1}")
[[ "$est_sature" -eq 1 ]] && { echo "UNKNOWN - Maximum inconnu pour ${metrique} : préciser -m <Go>"; exit $UNKNOWN; }

# --- Historique + régression linéaire (moindres carrés, valeurs centrées) ---
resultat=$(requete_sql "SELECT ctime, value FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL ${jours_histo} DAY) ORDER BY ctime;" | awk '
    { x[NR]=$1; y[NR]=$2; sx+=$1; sy+=$2 }
    END {
        if (NR < 10) { print "INSUFFISANT", NR; exit }
        mx=sx/NR; my=sy/NR;
        for (i=1; i<=NR; i++) { num += (x[i]-mx)*(y[i]-my); den += (x[i]-mx)^2 }
        pente = (den > 0) ? num/den : 0;
        # pente en octets/seconde -> croissance en octets/jour
        printf "OKCALC %d %.4f %.0f\n", NR, pente*86400, y[NR];
    }')

verifier_delai_sql

lire_champ() { echo "$resultat" | cut -d' ' -f"$1"; }
if [[ "$(lire_champ 1)" != "OKCALC" ]]; then
    echo "UNKNOWN - Historique insuffisant ($(lire_champ 2 2>/dev/null || echo 0) points < 10) sur ${jours_histo} jours"
    exit $UNKNOWN
fi

nb_points=$(lire_champ 2)
croissance_jour=$(lire_champ 3)
valeur_actuelle=$(lire_champ 4)

# --- Calculs de restitution ---
occupation_pct=$(awk "BEGIN {printf \"%.1f\", $valeur_actuelle / $valeur_max * 100}")
croissance_go=$(awk "BEGIN {printf \"%.3f\", $croissance_jour / 1073741824}")
croissance_positive=$(awk "BEGIN {print ($croissance_jour > 0) ? 1 : 0}")

if [[ "$croissance_positive" -eq 0 ]]; then
    jours_restants=9999
else
    jours_restants=$(awk "BEGIN {printf \"%.0f\", ($valeur_max - $valeur_actuelle) / $croissance_jour}")
    [[ "$jours_restants" -gt 9999 ]] && jours_restants=9999
fi

# --- Statut ---
libelle="${hote}/${service}/${metrique}"
perfdata="'jours_restants'=${jours_restants};${seuil_warning}:;${seuil_critical}:;0 'croissance_go_jour'=${croissance_go};;;0 'occupation_pct'=${occupation_pct}%;;;0;100 'nb_points'=${nb_points};;;0"

if [[ "$(awk "BEGIN {print ($valeur_actuelle >= $valeur_max) ? 1 : 0}")" -eq 1 ]]; then
    echo "CRITICAL - ${libelle} : maximum déjà atteint (occupation ${occupation_pct}%) | $perfdata"
    exit $CRITICAL
elif [[ "$croissance_positive" -eq 0 ]]; then
    echo "OK - ${libelle} : pas de croissance (occupation ${occupation_pct}%, ${nb_points} points sur ${jours_histo}j) | $perfdata"
    exit $OK
elif [[ "$jours_restants" -le "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : saturation estimée dans ${jours_restants} jours (croissance ${croissance_go} Go/j, occupation ${occupation_pct}%) | $perfdata"
    exit $CRITICAL
elif [[ "$jours_restants" -le "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : saturation estimée dans ${jours_restants} jours (croissance ${croissance_go} Go/j, occupation ${occupation_pct}%) | $perfdata"
    exit $WARNING
else
    echo "OK - ${libelle} : saturation estimée dans ${jours_restants} jours (croissance ${croissance_go} Go/j, occupation ${occupation_pct}%) | $perfdata"
    exit $OK
fi
