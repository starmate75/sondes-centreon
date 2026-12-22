#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_iscsi.sh
# Description : Vérifie les sessions iSCSI de l'initiateur : sessions actives
#               par rapport aux cibles déclarées, et erreurs de connexion
#               relevées dans le journal du noyau
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_iscsi.sh [-m <sessions|erreurs>] [-n <nb_attendu>]
#               [-f <regex_cible>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="sessions"
nb_attendu=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle="iSCSI"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        sessions sessions actives et cibles déclarées non connectées (défaut)
        erreurs  erreurs iSCSI dans le journal du noyau depuis 1 heure
  -n  Nombre de sessions attendu
  -f  Ne considérer que les cibles dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Nécessite les droits root (iscsiadm).
AIDE
}

while getopts "m:n:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) nb_attendu="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if [[ "$mode" == "erreurs" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=1
    [[ -z "$seuil_critical" ]] && seuil_critical=10
    command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }
    # Sans droit de lecture, journalctl rend une liste vide et non une erreur
    [[ -z "$(timeout 10 journalctl -q -n 1 _PID=1 --no-pager 2>/dev/null)" ]] && { echo "UNKNOWN - ${libelle} : journal du noyau illisible par $(id -un) (groupe systemd-journal)"; exit $UNKNOWN; }

    sortie=$(timeout "$delai" journalctl -k --since '1 hour ago' --no-pager 2>/dev/null | \
             grep -iE 'iscsi|connection.*(failed|error|reset)' | grep -iE 'error|failed|timeout|reset')
    nombre=$(echo "$sortie" | grep -c .)
    [[ -z "$sortie" ]] && nombre=0
    derniere=$(echo "$sortie" | tail -1 | cut -c1-140)

    perfdata="'erreurs'=${nombre};${seuil_warning};${seuil_critical};0"
    if [[ "$nombre" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${nombre} erreur(s) sur 1h - ${derniere} | ${perfdata}"; exit $CRITICAL
    elif [[ "$nombre" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${nombre} erreur(s) sur 1h - ${derniere} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : aucune erreur sur la dernière heure | ${perfdata}"
    exit $OK
fi

command -v iscsiadm >/dev/null 2>&1 || { echo "UNKNOWN - iscsiadm introuvable (paquet open-iscsi)"; exit $UNKNOWN; }

sessions=$(timeout "$delai" iscsiadm -m session 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sessions" | grep -qiE 'permission denied|must be root'; then
    echo "UNKNOWN - ${libelle} : droits root nécessaires"
    exit $UNKNOWN
fi

# iscsiadm sort en code 21 quand aucune session n'est active
if [[ $code -eq 21 ]] || echo "$sessions" | grep -qi 'No active sessions'; then
    nb_sessions=0
    liste_sessions=""
else
    liste_sessions=$(echo "$sessions" | grep -E 'iqn\.')
    [[ -n "$filtre" ]] && liste_sessions=$(echo "$liste_sessions" | grep -E "$filtre")
    nb_sessions=$(echo "$liste_sessions" | grep -c .)
fi

# Cibles déclarées dans la base de nœuds, qu'elles soient connectées ou non
noeuds=$(timeout "$delai" iscsiadm -m node 2>/dev/null | grep -E 'iqn\.')
[[ -n "$filtre" ]] && noeuds=$(echo "$noeuds" | grep -E "$filtre")
nb_noeuds=$(echo "$noeuds" | grep -c .)

perfdata="'sessions'=${nb_sessions};;;0 'cibles_declarees'=${nb_noeuds};;;0"

if [[ -n "$nb_attendu" ]]; then
    if [[ "$nb_sessions" -lt "$nb_attendu" ]]; then
        echo "CRITICAL - ${libelle} : ${nb_sessions} session(s) active(s) au lieu de ${nb_attendu} attendues | ${perfdata}"
        exit $CRITICAL
    fi
elif [[ "$nb_noeuds" -gt 0 && "$nb_sessions" -lt "$nb_noeuds" ]]; then
    echo "CRITICAL - ${libelle} : ${nb_sessions}/${nb_noeuds} cible(s) déclarée(s) connectée(s) | ${perfdata}"
    exit $CRITICAL
fi

if [[ "$nb_sessions" -eq 0 ]]; then
    echo "UNKNOWN - ${libelle} : aucune session active et aucune cible déclarée | ${perfdata}"
    exit $UNKNOWN
fi

echo "OK - ${libelle} : ${nb_sessions} session(s) active(s) sur ${nb_noeuds} cible(s) déclarée(s) | ${perfdata}"
exit $OK
