#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_coherence_config.sh
# Description : Compare la configuration Centreon au temps réel : services
#               configurés jamais vérifiés, objets présents en base temps réel
#               mais disparus de la configuration, et configuration non déployée
# Date        : 2026-10-21
# Version     : 1.2
# Usage       : ./check_centreon_coherence_config.sh -m <jamais_verifies|orphelins|non_deploye>
#               [-H <heures>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="jamais_verifies"
heures=24
seuil_warning=1
seuil_critical=10
libelle="Cohérence Centreon"
delai=50
fichier_conf="/etc/centreon/conf.pm"

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        jamais_verifies services activés, sur un hôte en marche, sans contrôle depuis
                        plus de 3 intervalles de ce service et -H heures (défaut)
        orphelins       objets encore en base temps réel mais retirés de la configuration
        non_deploye     pollers dont la configuration n'a pas été appliquée
  -H  Ancienneté en heures au-delà de laquelle un service est jugé figé (défaut 24)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 10)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum des requêtes en secondes (défaut 50)
  -f  Fichier conf.pm des identifiants MariaDB (défaut /etc/centreon/conf.pm)

À exécuter sur le serveur central. Lecture seule sur les bases Centreon.
AIDE
}

while getopts "m:H:w:c:l:t:f:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        H) heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        f) fichier_conf="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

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

interroger() {
    timeout "$delai" mariadb --defaults-extra-file="$fichier_options" -N -B -e "$1" 2>&1
}

case "$mode" in
    jamais_verifies)
        # Un service actif dont le dernier contrôle est ancien ne remonte plus rien :
        # panne d'agent, poller arrêté ou configuration jamais déployée
        requete="
        SELECT COUNT(*), IFNULL(GROUP_CONCAT(CONCAT(nom,'/',service) SEPARATOR ' '),'')
          FROM (
            SELECT h.name AS nom, s.description AS service
              FROM centreon_storage.services s
              JOIN centreon_storage.hosts h ON h.host_id = s.host_id
             WHERE s.enabled = 1 AND h.enabled = 1 AND s.active_checks = 1
               -- Hôte éteint (poste, NAS de secours) : ses services sont muets, c'est normal
               AND h.state = 0
               -- Jamais contrôlé : anormal seulement si le premier contrôle programmé est
               -- dépassé d'une heure (un service neuf attend jusqu'à un intervalle)
               AND ((IFNULL(s.last_check, 0) = 0 AND IFNULL(s.next_check, 0) > 0
                     AND s.next_check < UNIX_TIMESTAMP() - 3600)
                    OR (IFNULL(s.last_check, 0) > 0
                        AND s.last_check < UNIX_TIMESTAMP() - GREATEST(${heures} * 3600, 3 * s.check_interval * 60)))
             LIMIT 300
          ) AS figes;"
        sujet="service(s) sans contrôle depuis plus de 3 intervalles (min. ${heures} h)"
        metrique="services_figes"
        ;;

    orphelins)
        # Après une suppression en configuration, le broker marque l'objet disabled :
        # s'il reste enabled sans exister en configuration, la purge n'a pas eu lieu
        requete="
        SELECT COUNT(*), IFNULL(GROUP_CONCAT(nom SEPARATOR ' '),'')
          FROM (
            SELECT h.name AS nom
              FROM centreon_storage.hosts h
             WHERE h.enabled = 1
               AND NOT EXISTS (
                    SELECT 1 FROM centreon.host c
                     WHERE c.host_id = h.host_id AND c.host_register = '1' AND c.host_activate = '1')
             LIMIT 300
          ) AS orphelins;"
        sujet="hôte(s) en temps réel absent(s) de la configuration"
        metrique="hotes_orphelins"
        ;;

    non_deploye)
        requete="
        SELECT COUNT(*), IFNULL(GROUP_CONCAT(name SEPARATOR ' '),'')
          FROM (
            SELECT ns.name
              FROM centreon.nagios_server ns
             WHERE ns.ns_activate = '1' AND ns.updated = '1'
             LIMIT 100
          ) AS a_deployer;"
        sujet="poller(s) avec une configuration modifiée non déployée"
        metrique="pollers_non_deployes"
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (jamais_verifies, orphelins, non_deploye)"
        exit $UNKNOWN
        ;;
esac

sortie=$(interroger "$requete")
code=$?
if [[ $code -ne 0 ]] || [[ -z "$sortie" ]]; then
    echo "UNKNOWN - ${libelle} : base Centreon inaccessible ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $UNKNOWN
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
