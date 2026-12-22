#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_gorgone.sh
# Description : Surveille le démon Gorgone : service actif, modules chargés,
#               communication avec les pollers distants et erreurs répétées
#               dans son journal
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_centreon_gorgone.sh -m <service|modules|pollers|erreurs>
#               [-n <nb_modules>] [-H <heures>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly JOURNAL="/var/log/centreon-gorgone/gorgoned.log"

mode="service"
modules_attendus=""
port_api=8085
heures=1
seuil_warning=""
seuil_critical=""
libelle="Gorgone"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        service état du démon gorgoned et durée depuis son démarrage (défaut)
        modules nombre de modules chargés
        pollers pollers déclarés dont Gorgone n'a pas de nouvelle
        erreurs erreurs relevées dans le journal sur les dernières heures
  -n  Nombre de modules attendus (mode modules)
  -P  Port de l'API interne Gorgone (défaut 8085)
  -H  Période analysée en heures (mode erreurs, défaut 1)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

À exécuter sur le serveur central.
AIDE
}

while getopts "m:n:P:H:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) modules_attendus="$OPTARG" ;;
        P) port_api="$OPTARG" ;;
        H) heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

case "$mode" in
    service)
        command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - systemctl introuvable"; exit $UNKNOWN; }
        etat=$(timeout "$delai" systemctl is-active gorgoned 2>/dev/null)
        if [[ "$etat" != "active" ]]; then
            echo "CRITICAL - ${libelle} : service gorgoned ${etat:-inconnu} | 'actif'=0;;;0;1"
            exit $CRITICAL
        fi
        # Le timestamp monotonic se compte depuis le démarrage machine, pas depuis maintenant
        depuis=$(timeout 10 systemctl show gorgoned -p ActiveEnterTimestamp --value 2>/dev/null)
        horodatage=$(date -d "$depuis" +%s 2>/dev/null)
        minutes=0
        [[ -n "$horodatage" ]] && minutes=$(( ($(date +%s) - horodatage) / 60 ))
        perfdata="'actif'=1;;;0;1 'uptime_minutes'=${minutes};;;0"
        # Un démon qui vient de redémarrer signale souvent un plantage récent
        if [[ "$minutes" -lt 5 ]]; then
            echo "WARNING - ${libelle} : service actif mais démarré il y a ${minutes} minute(s) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : service actif depuis ${minutes} minute(s) | ${perfdata}"
        exit $OK
        ;;

    modules)
        command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
        # L'API interne liste les modules réellement chargés : le journal, lui, n'en parle pas
        reponse=$(timeout "$delai" curl -s -m "$delai" "http://127.0.0.1:${port_api}/api/internal/information" 2>/dev/null)
        if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : API interne injoignable sur le port ${port_api}"
            exit $CRITICAL
        fi
        charges=$(echo "$reponse" | jq -r '.data.modules | length // 0')
        noms=$(echo "$reponse" | jq -r '.data.modules | keys | join(" ")' 2>/dev/null)
        perfdata="'modules_charges'=${charges:-0};;;0"

        if [[ -n "$modules_attendus" ]] && [[ "${charges:-0}" -lt "$modules_attendus" ]]; then
            echo "CRITICAL - ${libelle} : ${charges} module(s) chargé(s) au lieu de ${modules_attendus} — ${noms} | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "${charges:-0}" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun module chargé"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${charges} module(s) chargé(s) — ${noms} | ${perfdata}"
        exit $OK
        ;;

    pollers)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        client=""
        for candidat in mariadb mysql; do
            command -v "$candidat" >/dev/null 2>&1 && { client="$candidat"; break; }
        done
        [[ -z "$client" ]] && { echo "UNKNOWN - Aucun client mysql/mariadb trouvé"; exit $UNKNOWN; }

        # Un poller distant sans instance vivante en temps réel ne dialogue plus
        sortie=$(timeout "$delai" "$client" -N -B -e "
            SELECT COUNT(*), IFNULL(GROUP_CONCAT(nom SEPARATOR ' '),'')
              FROM (
                SELECT ns.name AS nom
                  FROM centreon.nagios_server ns
                 WHERE ns.ns_activate = '1' AND ns.localhost = '0'
                   AND NOT EXISTS (
                        SELECT 1 FROM centreon_storage.instances i
                         WHERE i.name = ns.name AND i.running = 1
                           AND i.last_alive > UNIX_TIMESTAMP() - 600)
              ) AS muets;" 2>&1)
        code=$?
        [[ $code -ne 0 || -z "$sortie" ]] && { echo "CRITICAL - ${libelle} : base Centreon inaccessible"; exit $CRITICAL; }

        IFS=$'\t' read -r nombre noms <<< "$(echo "$sortie" | head -1)"
        [[ ! "$nombre" =~ ^[0-9]+$ ]] && { echo "UNKNOWN - ${libelle} : résultat illisible"; exit $UNKNOWN; }
        perfdata="'pollers_injoignables'=${nombre};${seuil_warning};${seuil_critical};0"

        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} poller(s) sans nouvelle depuis 10 min — ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} poller(s) sans nouvelle depuis 10 min — ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : tous les pollers distants dialoguent | ${perfdata}"
        exit $OK
        ;;

    erreurs)
        [[ -z "$seuil_warning"  ]] && seuil_warning=10
        [[ -z "$seuil_critical" ]] && seuil_critical=100
        [[ ! -r "$JOURNAL" ]] && { echo "UNKNOWN - ${libelle} : ${JOURNAL} illisible (droits insuffisants)"; exit $UNKNOWN; }

        depuis=$(date -d "${heures} hours ago" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
        nombre=$(timeout "$delai" awk -v depuis="$depuis" '
            match($0, /[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/) {
                horodatage = substr($0, RSTART, RLENGTH)
                if (horodatage >= depuis && tolower($0) ~ /error|severe|cannot|failed/) n++
            }
            END { print n+0 }' "$JOURNAL" 2>/dev/null)
        derniere=$(grep -iE 'error|severe|cannot|failed' "$JOURNAL" 2>/dev/null | tail -1 | cut -c1-140)
        perfdata="'erreurs'=${nombre:-0};${seuil_warning};${seuil_critical};0"

        if [[ "${nombre:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} erreur(s) sur ${heures}h — ${derniere} | ${perfdata}"; exit $CRITICAL
        elif [[ "${nombre:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} erreur(s) sur ${heures}h — ${derniere} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre:-0} erreur(s) sur ${heures}h | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (service, modules, pollers, erreurs)"
        exit $UNKNOWN
        ;;
esac
