#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_keepalived.sh
# Description : Surveille la haute disponibilité assurée par Keepalived : rôle
#               VRRP tenu par le nœud, adresses virtuelles portées et bascules
#               récentes. Équivalent NRPE d'une supervision VRRP en SNMP
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_keepalived.sh -m <role|adresses|bascules|service>
#               [-r <role_attendu>] [-a <adresse>] [-H <heures>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly FICHIER_ETAT="/tmp/keepalived.data"

mode="role"
role_attendu=""
adresse=""
heures=24
seuil_warning=""
seuil_critical=""
libelle="Keepalived"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        role     rôle VRRP tenu par ce nœud (défaut)
        adresses présence des adresses virtuelles sur les interfaces
        bascules changements d'état relevés sur les dernières heures
        service  démon keepalived actif
  -r  Rôle attendu : MASTER ou BACKUP (mode role)
  -a  Adresse virtuelle attendue (mode adresses)
  -H  Période analysée en heures (mode bascules, défaut 24)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

À exécuter sur le nœud lui-même. Le mode role demande les droits root.
AIDE
}

while getopts "m:r:a:H:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        r) role_attendu="$OPTARG" ;;
        a) adresse="$OPTARG" ;;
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
        etat=$(timeout "$delai" systemctl is-active keepalived 2>/dev/null)
        if [[ "$etat" == "active" ]]; then
            echo "OK - ${libelle} : démon actif | 'actif'=1;;;0;1"
            exit $OK
        fi
        # Un service absent n'est pas un service en panne
        if ! timeout 10 systemctl list-unit-files 2>/dev/null | grep -q '^keepalived'; then
            echo "UNKNOWN - ${libelle} : keepalived n'est pas installé sur ce système"
            exit $UNKNOWN
        fi
        echo "CRITICAL - ${libelle} : démon ${etat:-inactif} | 'actif'=0;;;0;1"
        exit $CRITICAL
        ;;

    role)
        pgrep -x keepalived >/dev/null 2>&1 || { echo "CRITICAL - ${libelle} : aucun processus keepalived | 'master'=0;;;0;1"; exit $CRITICAL; }
        # SIGUSR1 fait écrire l'état courant dans /tmp/keepalived.data
        sudo -n pkill -USR1 -x keepalived 2>/dev/null || {
            echo "UNKNOWN - ${libelle} : droits root nécessaires pour interroger l'état VRRP"
            exit $UNKNOWN
        }
        sleep 1
        [[ ! -r "$FICHIER_ETAT" ]] && { echo "UNKNOWN - ${libelle} : ${FICHIER_ETAT} non produit"; exit $UNKNOWN; }

        etats=$(grep -E 'State *=' "$FICHIER_ETAT" 2>/dev/null | sed 's/.*= *//' | tr -d ' ')
        [[ -z "$etats" ]] && { echo "UNKNOWN - ${libelle} : aucune instance VRRP déclarée"; exit $UNKNOWN; }
        maitres=$(echo "$etats" | grep -c '^MASTER$')
        secours=$(echo "$etats" | grep -c '^BACKUP$')
        defauts=$(echo "$etats" | grep -cvE '^(MASTER|BACKUP)$')
        perfdata="'master'=${maitres};;;0 'backup'=${secours};;;0 'defaut'=${defauts};;;0"

        if [[ "$defauts" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${defauts} instance(s) en état anormal ($(echo "$etats" | paste -sd' ' -)) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ -n "$role_attendu" ]]; then
            attendu_majuscule=$(echo "$role_attendu" | tr '[:lower:]' '[:upper:]')
            if ! echo "$etats" | grep -q "^${attendu_majuscule}$"; then
                echo "CRITICAL - ${libelle} : rôle ${attendu_majuscule} attendu, états relevés : $(echo "$etats" | paste -sd' ' -) | ${perfdata}"
                exit $CRITICAL
            fi
        fi
        echo "OK - ${libelle} : ${maitres} instance(s) MASTER, ${secours} BACKUP | ${perfdata}"
        exit $OK
        ;;

    adresses)
        command -v ip >/dev/null 2>&1 || { echo "UNKNOWN - commande ip introuvable"; exit $UNKNOWN; }
        if [[ -n "$adresse" ]]; then
            if ip -o addr show 2>/dev/null | awk -v a="${adresse%/*}" '{ split($4, p, "/"); if (p[1] == a) trouve = 1 } END { exit !trouve }'; then
                echo "OK - ${libelle} : adresse virtuelle ${adresse} portée par ce nœud | 'adresse_portee'=1;;;0;1"
                exit $OK
            fi
            # Sur un nœud BACKUP, ne pas porter l'adresse est le comportement normal
            echo "OK - ${libelle} : adresse virtuelle ${adresse} non portée (nœud en secours) | 'adresse_portee'=0;;;0;1"
            exit $OK
        fi
        # Sans adresse attendue, on dénombre les adresses secondaires
        nombre=$(ip -o addr show 2>/dev/null | grep -c 'secondary')
        echo "OK - ${libelle} : ${nombre} adresse(s) virtuelle(s) portée(s) | 'adresses_virtuelles'=${nombre};;;0"
        exit $OK
        ;;

    bascules)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }
        sortie=$(timeout "$delai" journalctl -u keepalived --since "${heures} hours ago" --no-pager 2>/dev/null \
                 | grep -iE 'entering (master|backup|fault) state')
        nombre=$(echo "$sortie" | grep -c .)
        [[ -z "$sortie" ]] && nombre=0
        derniere=$(echo "$sortie" | tail -1 | cut -c1-140)
        perfdata="'bascules'=${nombre};${seuil_warning};${seuil_critical};0"

        # Des bascules répétées trahissent un lien instable ou un script de suivi défaillant
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} bascule(s) sur ${heures}h — ${derniere} | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} bascule(s) sur ${heures}h — ${derniere} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucune bascule sur ${heures}h | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (role, adresses, bascules, service)"
        exit $UNKNOWN
        ;;
esac
