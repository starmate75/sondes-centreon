#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_anomalie_metrique.sh
# Description : Détection d'anomalie sur une métrique Centreon par bandes
#               dynamiques : apprend le comportement normal de l'heure courante
#               (moyenne ± écart-type sur N jours d'historique centreon_storage)
#               et alerte au z-score si la dernière valeur sort de la bande.
#               Tient compte de la saisonnalité journalière : 70% de CPU à 14h
#               peut être normal, anormal à 03h. Compagnon AIOps de
#               check_predictif_metrique.sh (même socle SQL via conf.pm).
#               S'exécute sur le serveur central (accès MariaDB via conf.pm).
# Date        : 2026-10-21
# Version     : 1.4
# Usage       : ./check_anomalie_metrique.sh -H <hôte> -S <service> -M <métrique>
#               [-j <jours_histo>] [-w <sigma_warning>] [-c <sigma_critical>]
#               [-d <deux|haut|bas>] [-a <âge_max_min>] [-s <plancher_sigma_pct>]
#               [-f <chemin_conf.pm>]
# Exemple     : ./check_anomalie_metrique.sh -H Centreon -S Cpu -M cpu -w 3 -c 4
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
sigma_warning=3
sigma_critical=4
direction="deux"
age_max=30
plancher_pct=5
fichier_conf="/etc/centreon/conf.pm"

usage() {
    echo "Usage: $(basename "$0") -H <hôte> -S <service> -M <métrique> [-j jours_histo] [-w sigma_warn] [-c sigma_crit] [-d deux|haut|bas] [-a âge_max_min] [-s plancher_sigma_pct] [-f conf.pm]"
    exit $UNKNOWN
}

while getopts "H:S:M:j:w:c:d:a:s:f:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        S) service="$OPTARG" ;;
        M) metrique="$OPTARG" ;;
        j) jours_histo="$OPTARG" ;;
        w) sigma_warning="$OPTARG" ;;
        c) sigma_critical="$OPTARG" ;;
        d) direction="$OPTARG" ;;
        a) age_max="$OPTARG" ;;
        s) plancher_pct="$OPTARG" ;;
        f) fichier_conf="$OPTARG" ;;
        h|*) usage ;;
    esac
done

[[ -z "$hote"     ]] && { echo "UNKNOWN - Hôte manquant (-H)";      exit $UNKNOWN; }
[[ -z "$service"  ]] && { echo "UNKNOWN - Service manquant (-S)";   exit $UNKNOWN; }
[[ -z "$metrique" ]] && { echo "UNKNOWN - Métrique manquante (-M)"; exit $UNKNOWN; }
[[ "$direction" != "deux" && "$direction" != "haut" && "$direction" != "bas" ]] && { echo "UNKNOWN - Direction invalide (-d deux|haut|bas)"; exit $UNKNOWN; }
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

# Budget de temps SQL : sous contention de data_bin, les requêtes peuvent dépasser
# service_check_timeout (60 s) et la sonde se faire tuer par le moteur — sans message.
# Budget GLOBAL (et non par requête) : 3 requêtes successives plafonnées chacune
# sous 60 s pouvaient cumuler au-delà (kill du 17/10/2026, pic de 02h30).
readonly BUDGET_SQL=50

# Exécute une requête SQL avec le temps restant du budget et renvoie le résultat
# brut (tabulations). Pose le drapeau de délai si le budget est épuisé (visible
# depuis un sous-shell ; SECONDS y poursuit le décompte du parent)
requete_sql() {
    local reste=$(( BUDGET_SQL - SECONDS ))
    (( reste < 1 )) && { : > "$drapeau_delai"; return 0; }
    timeout "$reste" mariadb --defaults-extra-file="$fichier_options" -N -B \
        --init-command="SET SESSION max_statement_time=${reste}" "$bdd_base" -e "$1" 2>/dev/null
    # max_statement_time peut couper avant timeout (code 1, pas 124) : on juge au temps écoulé
    (( SECONDS >= BUDGET_SQL )) && : > "$drapeau_delai"
    return 0
}

# Sort en UNKNOWN si le budget de temps SQL est épuisé
verifier_delai_sql() {
    [[ -f "$drapeau_delai" ]] && {
        echo "UNKNOWN - Délai SQL dépassé (budget ${BUDGET_SQL}s) : centreon_storage sous contention"
        exit $UNKNOWN
    }
    return 0
}

# --- Résolution de la métrique (id, unité) ---
echap_hote=${hote//\'/\'\'}
echap_service=${service//\'/\'\'}
echap_metrique=${metrique//\'/\'\'}
ligne_metrique=$(requete_sql "SELECT m.metric_id, IFNULL(m.unit_name,'') FROM index_data i JOIN metrics m ON m.index_id=i.id WHERE i.host_name='${echap_hote}' AND i.service_description='${echap_service}' AND m.metric_name='${echap_metrique}' LIMIT 1;")
verifier_delai_sql
[[ -z "$ligne_metrique" ]] && { echo "UNKNOWN - Métrique introuvable : ${hote}/${service}/${metrique}"; exit $UNKNOWN; }

metric_id=$(echo "$ligne_metrique" | cut -f1)
unite=$(echo "$ligne_metrique" | cut -f2)

# --- Dernière valeur + fraîcheur ---
# La borne sur ctime déclenche l'élagage de partitions : sans elle, MariaDB ouvre
# les 108 partitions de data_bin (une par jour de rétention) et trie le tout pour
# un seul enregistrement. 7 jours suffisent : au-delà de -a minutes la mesure est
# de toute façon rejetée comme périmée, quelques lignes plus bas.
readonly JOURS_RECHERCHE=7
ligne_actuelle=$(requete_sql "SELECT value, ctime, TIMESTAMPDIFF(MINUTE, FROM_UNIXTIME(ctime), NOW()) FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL ${JOURS_RECHERCHE} DAY) ORDER BY ctime DESC LIMIT 1;")
verifier_delai_sql
[[ -z "$ligne_actuelle" ]] && { echo "UNKNOWN - Aucune donnée depuis ${JOURS_RECHERCHE} jours pour ${hote}/${service}/${metrique}"; exit $UNKNOWN; }
valeur_actuelle=$(echo "$ligne_actuelle" | cut -f1)
age_minutes=$(echo "$ligne_actuelle" | cut -f3)
if [[ "$age_minutes" -gt "$age_max" ]]; then
    echo "UNKNOWN - Dernière mesure trop ancienne (${age_minutes} min > ${age_max} min) pour ${hote}/${service}/${metrique}"
    exit $UNKNOWN
fi

# --- Profil de l'heure courante : moyenne ± écart-type sur l'historique ---
# On exclut les 30 dernières minutes pour qu'une anomalie en cours
# n'élargisse pas la bande qui doit justement la détecter.
profil=$(requete_sql "SELECT COUNT(*), IFNULL(AVG(value),0), IFNULL(STDDEV_SAMP(value),0) FROM data_bin WHERE id_metric=${metric_id} AND value IS NOT NULL AND ctime >= UNIX_TIMESTAMP(NOW() - INTERVAL ${jours_histo} DAY) AND ctime < UNIX_TIMESTAMP(NOW() - INTERVAL 30 MINUTE) AND HOUR(FROM_UNIXTIME(ctime)) = HOUR(NOW());")
verifier_delai_sql
nb_points=$(echo "$profil" | cut -f1)
moyenne=$(echo "$profil" | cut -f2)
ecart_type=$(echo "$profil" | cut -f3)

if [[ -z "$nb_points" || "$nb_points" -lt 30 ]]; then
    echo "UNKNOWN - Historique insuffisant pour l'heure courante (${nb_points:-0} points < 30 sur ${jours_histo}j)"
    exit $UNKNOWN
fi

# --- Z-score avec plancher d'écart-type ---
# Un écart-type quasi nul (métrique très stable) rendrait le moindre frémissement
# critique : on impose un plancher = plancher_pct % de |moyenne| (mini 1e-6).
heure=$(date +%H)
calculs=$(awk -v v="$valeur_actuelle" -v m="$moyenne" -v s="$ecart_type" \
              -v pl="$plancher_pct" -v kw="$sigma_warning" -v kc="$sigma_critical" 'BEGIN {
    plancher = (m < 0 ? -m : m) * pl / 100;
    if (plancher < 0.000001) plancher = 0.000001;
    sigma = (s > plancher) ? s : plancher;
    z = (v - m) / sigma;
    printf "%.2f %.4f %.4f %.4f", z, m - kw*sigma, m + kw*sigma, sigma;
}')
zscore=$(echo "$calculs" | cut -d' ' -f1)
borne_basse=$(echo "$calculs" | cut -d' ' -f2)
borne_haute=$(echo "$calculs" | cut -d' ' -f3)
sigma_eff=$(echo "$calculs" | cut -d' ' -f4)

# Z-score retenu selon la direction surveillée (haut = dépassements seulement,
# bas = effondrements seulement, deux = valeur absolue)
z_retenu=$(awk -v z="$zscore" -v d="$direction" 'BEGIN {
    if (d == "haut")      print (z > 0) ?  z : 0;
    else if (d == "bas")  print (z < 0) ? -z : 0;
    else                  print (z < 0) ? -z : z;
}')

# --- Statut ---
libelle="${hote}/${service}/${metrique}"
moyenne_aff=$(awk -v m="$moyenne" 'BEGIN {printf "%.2f", m}')
sigma_aff=$(awk -v s="$sigma_eff" 'BEGIN {printf "%.2f", s}')
resume="valeur ${valeur_actuelle}${unite} à ${heure}h (habitude ${moyenne_aff}${unite} ±${sigma_aff}, z=${zscore}, ${nb_points} pts/${jours_histo}j)"
perfdata="'valeur'=${valeur_actuelle}${unite};;;; 'moyenne_heure'=${moyenne_aff};;;; 'borne_basse'=${borne_basse};;;; 'borne_haute'=${borne_haute};;;; 'zscore'=${zscore};${sigma_warning};${sigma_critical};; 'nb_points'=${nb_points};;;0"

est_critique=$(awk -v z="$z_retenu" -v s="$sigma_critical" 'BEGIN {print (z >= s) ? 1 : 0}')
est_warning=$(awk -v z="$z_retenu" -v s="$sigma_warning" 'BEGIN {print (z >= s) ? 1 : 0}')

if [[ "$est_critique" -eq 1 ]]; then
    echo "CRITICAL - ${libelle} : anomalie forte, ${resume} | $perfdata"
    exit $CRITICAL
elif [[ "$est_warning" -eq 1 ]]; then
    echo "WARNING - ${libelle} : anomalie, ${resume} | $perfdata"
    exit $WARNING
else
    echo "OK - ${libelle} : conforme, ${resume} | $perfdata"
    exit $OK
fi
