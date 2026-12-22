#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_pollers_ecart.sh
# Description : Compare les pollers entre eux : latence de contrôle, retard
#               d'exécution, déséquilibre du nombre d'hôtes et pollers dont les
#               données ne remontent plus au central
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_centreon_pollers_ecart.sh -m <latence|equilibre|remontee>
#               [-P <poller>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="latence"
poller=""
seuil_warning=""
seuil_critical=""
libelle="Pollers Centreon"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        latence   latence de contrôle la plus élevée du parc, en secondes (défaut)
        equilibre écart de charge entre le poller le plus et le moins chargé, en %
        remontee  pollers dont les données ne remontent plus au central
  -P  Restreindre à ce poller
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

À exécuter sur le serveur central. Lecture seule sur centreon_storage.
AIDE
}

while getopts "m:P:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        P) poller="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

client=""
for candidat in mariadb mysql; do
    command -v "$candidat" >/dev/null 2>&1 && { client="$candidat"; break; }
done
[[ -z "$client" ]] && { echo "UNKNOWN - Aucun client mysql/mariadb trouvé"; exit $UNKNOWN; }

filtre=""
[[ -n "$poller" ]] && filtre="AND i.name = '${poller}'"

interroger() {
    timeout "$delai" "$client" -N -B -e "$1" 2>&1
}

case "$mode" in
    latence)
        [[ -z "$seuil_warning"  ]] && seuil_warning=30
        [[ -z "$seuil_critical" ]] && seuil_critical=120
        # La latence vit sur chaque service, pas sur l'instance : la table instances
        # n'expose aucune colonne de latence depuis Centreon 22
        sortie=$(interroger "
            SELECT i.name, ROUND(MAX(s.latency), 2), ROUND(AVG(s.latency), 2), COUNT(*)
              FROM centreon_storage.services s
              JOIN centreon_storage.hosts h ON h.host_id = s.host_id
              JOIN centreon_storage.instances i ON i.instance_id = h.instance_id
             WHERE s.enabled = 1 AND h.enabled = 1 AND i.deleted = 0 ${filtre}
             GROUP BY i.name
             ORDER BY MAX(s.latency) DESC LIMIT 1;")
        [[ -z "$sortie" ]] && { echo "UNKNOWN - ${libelle} : aucun poller actif trouvé"; exit $UNKNOWN; }

        IFS=$'\t' read -r nom latence_max latence_moyenne nb_services <<< "$(echo "$sortie" | head -1)"
        [[ -z "$nom" ]] && { echo "CRITICAL - ${libelle} : centreon_storage inaccessible"; exit $CRITICAL; }
        [[ ! "$latence_max" =~ ^[0-9.]+$ ]] && { echo "UNKNOWN - ${libelle} : latence illisible"; exit $UNKNOWN; }
        latence_service="$latence_max"
        perfdata="'latence_max'=${latence_max}s;${seuil_warning};${seuil_critical};0 'latence_moyenne'=${latence_moyenne}s;;;0 'services'=${nb_services};;;0"

        if awk -v v="$latence_service" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${nom} accuse ${latence_max}s de latence (moyenne ${latence_moyenne}s sur ${nb_services} services) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$latence_service" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${nom} accuse ${latence_max}s de latence (moyenne ${latence_moyenne}s sur ${nb_services} services) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : latence maximale ${latence_max}s sur ${nom}, moyenne ${latence_moyenne}s | ${perfdata}"
        exit $OK
        ;;

    equilibre)
        [[ -z "$seuil_warning"  ]] && seuil_warning=200
        [[ -z "$seuil_critical" ]] && seuil_critical=500
        sortie=$(interroger "
            SELECT COUNT(DISTINCT i.instance_id),
                   IFNULL(MAX(compte.nb), 0), IFNULL(MIN(compte.nb), 0)
              FROM centreon_storage.instances i
              LEFT JOIN (SELECT instance_id, COUNT(*) AS nb
                           FROM centreon_storage.hosts WHERE enabled = 1 GROUP BY instance_id) AS compte
                     ON compte.instance_id = i.instance_id
             WHERE i.deleted = 0 AND i.running = 1;")
        IFS=$'\t' read -r nombre maximum minimum <<< "$(echo "$sortie" | head -1)"
        [[ ! "$nombre" =~ ^[0-9]+$ ]] && { echo "CRITICAL - ${libelle} : centreon_storage inaccessible"; exit $CRITICAL; }

        # Un seul poller : la notion d'équilibre n'a pas de sens
        if [[ "$nombre" -le 1 ]]; then
            echo "OK - ${libelle} : un seul poller actif (${maximum} hôte(s)), équilibre sans objet | 'hotes_max'=${maximum};;;0 'pollers'=${nombre};;;0"
            exit $OK
        fi
        [[ "${minimum:-0}" -eq 0 ]] && minimum=1
        ecart=$(awk -v a="$maximum" -v b="$minimum" 'BEGIN{ printf "%.0f", a*100/b }')
        perfdata="'ecart'=${ecart}%;${seuil_warning};${seuil_critical};0 'hotes_max'=${maximum};;;0 'hotes_min'=${minimum};;;0 'pollers'=${nombre};;;0"

        if [[ "$ecart" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : charge de ${maximum} contre ${minimum} hôtes (${ecart}%) sur ${nombre} pollers | ${perfdata}"; exit $CRITICAL
        elif [[ "$ecart" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : charge de ${maximum} contre ${minimum} hôtes (${ecart}%) sur ${nombre} pollers | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} pollers, de ${minimum} à ${maximum} hôtes | ${perfdata}"
        exit $OK
        ;;

    remontee)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        sortie=$(interroger "
            SELECT COUNT(*), IFNULL(GROUP_CONCAT(nom SEPARATOR ' '),'')
              FROM (
                SELECT i.name AS nom
                  FROM centreon_storage.instances i
                 -- running = 0 : moteur arrêté proprement, donc muet lui aussi
                 WHERE i.deleted = 0
                   AND (i.running = 0 OR i.last_alive < UNIX_TIMESTAMP() - 600)
                 LIMIT 100
              ) AS muets;")
        IFS=$'\t' read -r nombre noms <<< "$(echo "$sortie" | head -1)"
        [[ ! "$nombre" =~ ^[0-9]+$ ]] && { echo "CRITICAL - ${libelle} : centreon_storage inaccessible"; exit $CRITICAL; }
        perfdata="'pollers_muets'=${nombre};${seuil_warning};${seuil_critical};0"

        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} poller(s) sans remontée depuis 10 min — ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} poller(s) sans remontée depuis 10 min — ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : tous les pollers remontent leurs données | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (latence, equilibre, remontee)"
        exit $UNKNOWN
        ;;
esac
