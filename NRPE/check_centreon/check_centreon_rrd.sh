#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_rrd.sh
# Description : Contrôle la cohérence des fichiers RRD : métriques déclarées sans
#               fichier, fichiers RRD orphelins, courbes figées et heartbeat
#               incompatible avec l'intervalle de contrôle. Chaque fichier est
#               jugé au regard de l'intervalle réel de SON service (base temps
#               réel) : un RRD est figé si son service actif a été contrôlé
#               récemment mais que le fichier n'est plus écrit depuis plus de
#               3 intervalles (et -H heures) ; son heartbeat est trop court
#               s'il fait moins de 2 intervalles — au-delà, rrdtool invalide
#               chaque point et le graphe reste vide sans aucune erreur.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_centreon_rrd.sh -m <manquants|orphelins|figes|heartbeat>
#               [-d <repertoire>] [-H <heures>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-f <conf.pm>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_DEFAUT="/var/lib/centreon/metrics"
readonly DELAI_SQL=45

mode="manquants"
repertoire=""
heures=24
seuil_warning=1
seuil_critical=10
libelle="RRD Centreon"
fichier_conf="/etc/centreon/conf.pm"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        manquants métriques actives sans fichier RRD (défaut)
        orphelins fichiers RRD sans métrique correspondante
        figes     RRD d'un service actif, contrôlé récemment, non écrit depuis
                  plus de 3 intervalles de ce service (et au moins -H heures)
        heartbeat RRD dont le heartbeat fait moins de 2 intervalles de son service
                  (seuls les services contrôlés moins souvent que toutes les 5 min)
  -d  Répertoire des métriques (défaut ${REPERTOIRE_DEFAUT})
  -H  Ancienneté minimale en heures pour juger un RRD figé (défaut 24)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 10)
  -l  Libellé affiché dans la sortie
  -f  Fichier conf.pm des identifiants MariaDB (défaut ${fichier_conf})

À exécuter sur le serveur central. Lecture seule.
AIDE
}

while getopts "m:d:H:w:c:l:f:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        d) repertoire="$OPTARG" ;;
        H) heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        f) fichier_conf="$OPTARG" ;;
        t) ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$repertoire" ]] && repertoire="$REPERTOIRE_DEFAUT"
[[ ! -d "$repertoire" ]] && { echo "UNKNOWN - ${libelle} : ${repertoire} introuvable"; exit $UNKNOWN; }
[[ ! -r "$repertoire" ]] && { echo "UNKNOWN - ${libelle} : ${repertoire} illisible (droits insuffisants)"; exit $UNKNOWN; }
[[ ! -r "$fichier_conf" ]] && { echo "UNKNOWN - ${libelle} : ${fichier_conf} illisible"; exit $UNKNOWN; }

# ── Identifiants MariaDB lus dans conf.pm (jamais de mot de passe en dur) ──
lire_conf() {
    sed -n "s/^\\\$$1[[:space:]]*=[[:space:]]*[\"']\(.*\)[\"'][[:space:]]*;.*/\1/p" "$fichier_conf" | head -1
}
bdd_user=$(lire_conf mysql_user)
bdd_pass=$(lire_conf mysql_passwd)
bdd_hote=$(lire_conf mysql_host)
[[ -z "$bdd_hote" ]] && bdd_hote="localhost"
[[ -z "$bdd_user" || -z "$bdd_pass" ]] && { echo "UNKNOWN - ${libelle} : identifiants MariaDB introuvables dans ${fichier_conf}"; exit $UNKNOWN; }
bdd_port="3306"
if [[ "$bdd_hote" == *:* ]]; then
    bdd_port="${bdd_hote##*:}"
    bdd_hote="${bdd_hote%%:*}"
fi
# Fichier d'options temporaire : le mot de passe n'apparaît jamais dans 'ps'
fichier_options=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$fichier_options"' EXIT
chmod 600 "$fichier_options"
printf '[client]\nuser=%s\npassword=%s\nhost=%s\nport=%s\n' "$bdd_user" "$bdd_pass" "$bdd_hote" "$bdd_port" > "$fichier_options"

# Exécute une requête ; sort en UNKNOWN si la base ne répond pas
interroger() {
    local sortie
    sortie=$(timeout "$DELAI_SQL" mariadb --defaults-extra-file="$fichier_options" -N -B -e "$1" 2>&1)
    if [[ $? -ne 0 ]]; then
        echo "UNKNOWN - ${libelle} : requête MariaDB en échec ($(head -n1 <<< "$sortie" | cut -c1-100))"
        exit $UNKNOWN
    fi
    printf '%s\n' "$sortie"
}

maintenant=$(date +%s)
case "$mode" in
    manquants|orphelins)
        # Les métriques dont le graphe est actif doivent avoir leur fichier <metric_id>.rrd
        metriques=$(interroger "
            SELECT m.metric_id FROM centreon_storage.metrics m
              JOIN centreon_storage.index_data i ON i.id = m.index_id
             WHERE i.trashed = '0';") || exit $UNKNOWN
        [[ -z "$metriques" ]] && { echo "UNKNOWN - ${libelle} : aucune métrique en base"; exit $UNKNOWN; }
        # Les fichiers tmpl_* sont les modèles du broker pour créer les RRD, pas des métriques
        fichiers=$(find "$repertoire" -maxdepth 1 -regex '.*/[0-9]+\.rrd' -printf '%f\n' 2>/dev/null | sed 's/\.rrd$//')
        if [[ "$mode" == "manquants" ]]; then
            liste=$(comm -23 <(sort -u <<< "$metriques") <(sort -u <<< "$fichiers"))
            sujet="métrique(s) sans fichier RRD"
            metrique_perf="metriques_sans_rrd"
        else
            liste=$(comm -13 <(sort -u <<< "$metriques") <(sort -u <<< "$fichiers"))
            sujet="fichier(s) RRD orphelin(s)"
            metrique_perf="rrd_orphelins"
        fi
        nombre=$(grep -c . <<< "$liste")
        apercu=$(head -20 <<< "$liste" | paste -sd' ' - | cut -c1-140)
        ;;

    figes|heartbeat)
        # métrique<TAB>intervalle (s)<TAB>dernier contrôle<TAB>hôte/service
        filtre=""
        if [[ "$mode" == "heartbeat" ]] && ! command -v rrdtool >/dev/null 2>&1; then
            echo "UNKNOWN - ${libelle} : rrdtool introuvable"
            exit $UNKNOWN
        fi
        [[ "$mode" == "heartbeat" ]] && filtre="AND s.check_interval > 5"
        lignes=$(interroger "
            SELECT m.metric_id, ROUND(s.check_interval * 60), IFNULL(s.last_check, 0), CONCAT(h.name, '/', s.description)
              FROM centreon_storage.metrics m
              JOIN centreon_storage.index_data i ON i.id = m.index_id
              JOIN centreon_storage.services s ON s.host_id = i.host_id AND s.service_id = i.service_id
              JOIN centreon_storage.hosts h ON h.host_id = s.host_id
             WHERE i.trashed = '0' AND s.enabled = 1 AND h.enabled = 1 AND s.active_checks = 1
               AND s.check_interval > 0 ${filtre}
               -- Métrique encore produite par le service : une métrique obsolète (ex. cpu_2
               -- d'une VM passée de 4 à 2 processeurs) n'est plus écrite, et c'est normal
               AND (s.perfdata LIKE CONCAT('%''', m.metric_name, '''=%')
                    OR s.perfdata LIKE CONCAT(m.metric_name, '=%')
                    OR s.perfdata LIKE CONCAT('% ', m.metric_name, '=%'));") || exit $UNKNOWN
        nombre=0
        declare -A services_touches=()
        while IFS=$'\t' read -r id intervalle dernier service; do
            fichier="${repertoire}/${id}.rrd"
            [[ -f "$fichier" ]] || continue
            if [[ "$mode" == "figes" ]]; then
                # Le service tourne (contrôlé depuis moins de 2 intervalles)…
                (( maintenant - dernier > 2 * intervalle )) && continue
                # …mais son fichier n'est plus écrit depuis plus de 3 intervalles et -H heures
                limite=$(( 3 * intervalle > heures * 3600 ? 3 * intervalle : heures * 3600 ))
                (( maintenant - $(stat -c %Y "$fichier") <= limite )) && continue
            else
                battement=$(rrdtool info "$fichier" 2>/dev/null | grep -m1 'minimal_heartbeat' | grep -oE '[0-9]+$')
                [[ -z "$battement" ]] && continue
                (( battement >= 2 * intervalle )) && continue
            fi
            (( nombre++ ))
            services_touches[$service]=1
        done <<< "$lignes"
        if [[ "$mode" == "figes" ]]; then
            sujet="RRD non écrit(s) alors que leur service tourne"
            metrique_perf="rrd_figes"
        else
            sujet="RRD dont le heartbeat est inférieur à 2 intervalles de contrôle (graphe vide)"
            metrique_perf="rrd_heartbeat_court"
        fi
        apercu=$(printf '%s\n' "${!services_touches[@]}" | sort | head -10 | paste -sd',' - | sed 's/,/ \/ /g' | cut -c1-200)
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (manquants, orphelins, figes, heartbeat)"
        exit $UNKNOWN
        ;;
esac

perfdata="'${metrique_perf}'=${nombre};${seuil_warning};${seuil_critical};0"

if [[ "${nombre:-0}" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet} — ${apercu} | ${perfdata}"
    exit $CRITICAL
elif [[ "${nombre:-0}" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet} — ${apercu} | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : aucun ${sujet} | ${perfdata}"
exit $OK
