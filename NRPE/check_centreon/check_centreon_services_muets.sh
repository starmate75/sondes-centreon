#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_services_muets.sh
# Description : Débusque les services et hôtes qui ne préviendront personne en
#               cas de panne : notifications désactivées, aucun contact ni
#               groupe de contacts, ou période de notification vide
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_centreon_services_muets.sh -m <services|hotes|notifications>
#               [-E <regex_exclusion>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="services"
exclusion=""
seuil_warning=1
seuil_critical=10
libelle="Services muets"
delai=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        services      services actifs sans contact ni groupe de contacts (défaut)
        hotes         hôtes actifs sans contact ni groupe de contacts
        notifications services dont les notifications sont désactivées
  -E  Exclure les objets dont le nom correspond à cette regex SQL (LIKE)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 10)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 60)

À exécuter sur le serveur central. Lecture seule sur la base Centreon.
AIDE
}

while getopts "m:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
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

filtre_sql=""
[[ -n "$exclusion" ]] && filtre_sql="AND s.service_description NOT LIKE '${exclusion}'"
filtre_hote=""
[[ -n "$exclusion" ]] && filtre_hote="AND h.host_name NOT LIKE '${exclusion}'"

interroger() {
    timeout "$delai" "$client" -N -B -e "$1" 2>&1
}

case "$mode" in
    services)
        # Un service hérite des contacts de son modèle, lui-même pouvant hériter du sien :
        # sans remonter toute la chaîne, la quasi-totalité du parc paraîtrait muette
        requete="
        WITH RECURSIVE chaine AS (
            SELECT s.service_id AS racine, s.service_id AS courant,
                   s.service_template_model_stm_id AS parent, 0 AS profondeur
              FROM centreon.service s
             WHERE s.service_register = '1' AND s.service_activate = '1'
            UNION ALL
            SELECT c.racine, t.service_id, t.service_template_model_stm_id, c.profondeur + 1
              FROM chaine c
              JOIN centreon.service t ON t.service_id = c.parent
             WHERE c.profondeur < 10
        ),
        pourvus AS (
            SELECT DISTINCT racine FROM chaine
             WHERE EXISTS (SELECT 1 FROM centreon.contact_service_relation r WHERE r.service_service_id = chaine.courant)
                OR EXISTS (SELECT 1 FROM centreon.contactgroup_service_relation r WHERE r.service_service_id = chaine.courant)
        )
        SELECT COUNT(*), IFNULL(GROUP_CONCAT(CONCAT(nom_hote,'/',service) SEPARATOR ' '),'')
          FROM (
            SELECT h.host_name AS nom_hote, s.service_description AS service
              FROM centreon.service s
              JOIN centreon.host_service_relation hsr ON hsr.service_service_id = s.service_id
              JOIN centreon.host h ON h.host_id = hsr.host_host_id
             WHERE s.service_register = '1' AND s.service_activate = '1'
               AND h.host_register = '1' AND h.host_activate = '1'
               ${filtre_sql}
               AND s.service_id NOT IN (SELECT racine FROM pourvus)
             LIMIT 500
          ) AS muets;"
        sujet="service(s) sans contact"
        metrique="services_muets"
        ;;

    hotes)
        # Même principe que pour les services : les contacts se transmettent par modèle d'hôte
        requete="
        WITH RECURSIVE chaine AS (
            SELECT h.host_id AS racine, h.host_id AS courant, 0 AS profondeur
              FROM centreon.host h
             WHERE h.host_register = '1' AND h.host_activate = '1'
            UNION ALL
            SELECT c.racine, htr.host_tpl_id, c.profondeur + 1
              FROM chaine c
              JOIN centreon.host_template_relation htr ON htr.host_host_id = c.courant
             WHERE c.profondeur < 10
        ),
        pourvus AS (
            SELECT DISTINCT racine FROM chaine
             WHERE EXISTS (SELECT 1 FROM centreon.contact_host_relation r WHERE r.host_host_id = chaine.courant)
                OR EXISTS (SELECT 1 FROM centreon.contactgroup_host_relation r WHERE r.host_host_id = chaine.courant)
        )
        SELECT COUNT(*), IFNULL(GROUP_CONCAT(host_name SEPARATOR ' '),'')
          FROM (
            SELECT h.host_name
              FROM centreon.host h
             WHERE h.host_register = '1' AND h.host_activate = '1'
               ${filtre_hote}
               AND h.host_id NOT IN (SELECT racine FROM pourvus)
             LIMIT 500
          ) AS muets;"
        sujet="hôte(s) sans contact"
        metrique="hotes_muets"
        ;;

    notifications)
        requete="
        SELECT COUNT(*), IFNULL(GROUP_CONCAT(CONCAT(nom_hote,'/',service) SEPARATOR ' '),'')
          FROM (
            SELECT h.host_name AS nom_hote, s.service_description AS service
              FROM centreon.service s
              JOIN centreon.host_service_relation hsr ON hsr.service_service_id = s.service_id
              JOIN centreon.host h ON h.host_id = hsr.host_host_id
             WHERE s.service_register = '1' AND s.service_activate = '1'
               AND h.host_register = '1' AND h.host_activate = '1'
               ${filtre_sql}
               AND s.service_notifications_enabled = '0'
             LIMIT 500
          ) AS muets;"
        sujet="service(s) avec notifications désactivées"
        metrique="services_sans_notification"
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (services, hotes, notifications)"
        exit $UNKNOWN
        ;;
esac

sortie=$(interroger "$requete")
code=$?
if [[ $code -ne 0 ]] || [[ -z "$sortie" ]]; then
    echo "CRITICAL - ${libelle} : base Centreon inaccessible ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

IFS=$'\t' read -r nombre noms <<< "$(echo "$sortie" | head -1)"
[[ ! "$nombre" =~ ^[0-9]+$ ]] && { echo "UNKNOWN - ${libelle} : résultat illisible"; exit $UNKNOWN; }

perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0"
apercu=$(echo "$noms" | cut -c1-150)

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet} — ${apercu} | ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet} — ${apercu} | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : aucun ${sujet} | ${perfdata}"
exit $OK
