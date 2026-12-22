#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_auditd.sh
# Description : Contrôle le sous-système d'audit : démon actif, règles chargées,
#               événements perdus faute de tampon et anomalies relevées sur la
#               période
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_auditd.sh [-m <service|regles|perdus|anomalies>]
#               [-n <nb_regles>] [-H <heures>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="service"
regles_attendues=""
heures=24
seuil_warning=""
seuil_critical=""
libelle="Auditd"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        service   démon auditd actif (défaut)
        regles    nombre de règles d'audit chargées
        perdus    événements perdus faute de tampon
        anomalies événements d'anomalie sur les dernières heures
  -n  Nombre minimal de règles attendu (mode regles)
  -H  Période analysée en heures (mode anomalies, défaut 24)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Nécessite les droits root pour auditctl et ausearch.
AIDE
}

while getopts "m:n:H:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) regles_attendues="$OPTARG" ;;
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
        etat=$(timeout "$delai" systemctl is-active auditd 2>/dev/null)
        if [[ "$etat" == "active" ]]; then
            echo "OK - ${libelle} : démon actif | 'actif'=1;;;0;1"
            exit $OK
        fi
        # auditd absent n'est pas la même chose qu'auditd en panne
        if ! timeout 10 systemctl list-unit-files 2>/dev/null | grep -q '^auditd'; then
            echo "UNKNOWN - ${libelle} : auditd n'est pas installé sur ce système"
            exit $UNKNOWN
        fi
        echo "CRITICAL - ${libelle} : démon ${etat:-inactif} | 'actif'=0;;;0;1"
        exit $CRITICAL
        ;;

    regles)
        command -v auditctl >/dev/null 2>&1 || { echo "UNKNOWN - auditctl introuvable (paquet auditd)"; exit $UNKNOWN; }
        sortie=$(timeout "$delai" sudo -n auditctl -l 2>&1)
        if echo "$sortie" | grep -qiE 'sudo:|permission denied|operation not permitted'; then
            echo "UNKNOWN - ${libelle} : droits root nécessaires pour auditctl"
            exit $UNKNOWN
        fi
        if echo "$sortie" | grep -qi 'No rules'; then
            echo "CRITICAL - ${libelle} : aucune règle d'audit chargée | 'regles'=0;;;0"
            exit $CRITICAL
        fi
        nombre=$(echo "$sortie" | grep -c '^-')
        perfdata="'regles'=${nombre};;;0"

        if [[ -n "$regles_attendues" ]] && [[ "$nombre" -lt "$regles_attendues" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} règle(s) chargée(s) au lieu de ${regles_attendues} | ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${nombre} règle(s) d'audit chargée(s) | ${perfdata}"
        exit $OK
        ;;

    perdus)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=100
        command -v auditctl >/dev/null 2>&1 || { echo "UNKNOWN - auditctl introuvable (paquet auditd)"; exit $UNKNOWN; }
        sortie=$(timeout "$delai" sudo -n auditctl -s 2>&1)
        if echo "$sortie" | grep -qiE 'sudo:|permission denied'; then
            echo "UNKNOWN - ${libelle} : droits root nécessaires pour auditctl"
            exit $UNKNOWN
        fi
        perdus=$(echo "$sortie" | grep -oE 'lost [0-9]+' | grep -oE '[0-9]+')
        tampon=$(echo "$sortie" | grep -oE 'backlog [0-9]+' | grep -oE '[0-9]+' | head -1)
        [[ -z "$perdus" ]] && { echo "UNKNOWN - ${libelle} : statistiques d'audit illisibles"; exit $UNKNOWN; }
        perfdata="'evenements_perdus'=${perdus};${seuil_warning};${seuil_critical};0 'file_attente'=${tampon:-0};;;0"

        # Des événements perdus signifient des traces d'audit incomplètes
        if [[ "$perdus" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${perdus} événement(s) perdu(s), traces incomplètes | ${perfdata}"; exit $CRITICAL
        elif [[ "$perdus" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${perdus} événement(s) perdu(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucun événement perdu, file d'attente à ${tampon:-0} | ${perfdata}"
        exit $OK
        ;;

    anomalies)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=20
        command -v ausearch >/dev/null 2>&1 || { echo "UNKNOWN - ausearch introuvable (paquet auditd)"; exit $UNKNOWN; }
        # Date et heure en deux arguments, au format de la locale transmise à ausearch
        debut=$(date -d "${heures} hours ago" +%s)
        sortie=$(LC_ALL=C timeout "$delai" sudo -n ausearch -m ANOM_ABEND,ANOM_PROMISCUOUS,ANOM_LOGIN_FAILURES \
                 --start "$(LC_ALL=C date -d "@${debut}" +%x)" "$(date -d "@${debut}" +%H:%M:%S)" 2>&1)
        code=$?
        if echo "$sortie" | grep -qiE 'sudo:|permission denied'; then
            echo "UNKNOWN - ${libelle} : droits root nécessaires pour ausearch"
            exit $UNKNOWN
        fi
        if echo "$sortie" | grep -qi '<no matches>'; then
            nombre=0
        elif [[ $code -ne 0 ]]; then
            echo "UNKNOWN - ${libelle} : ausearch a échoué ($(echo "$sortie" | head -1 | cut -c1-120))"
            exit $UNKNOWN
        else
            nombre=$(echo "$sortie" | grep -c '^type=')
        fi
        perfdata="'anomalies'=${nombre};${seuil_warning};${seuil_critical};0"

        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} anomalie(s) sur ${heures}h | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} anomalie(s) sur ${heures}h | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucune anomalie sur ${heures}h | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (service, regles, perdus, anomalies)"
        exit $UNKNOWN
        ;;
esac
