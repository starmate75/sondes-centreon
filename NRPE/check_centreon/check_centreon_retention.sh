#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_retention.sh
# Description : Surveille les fichiers de rétention du broker Centreon : volume
#               accumulé, fichiers non traités et âge du plus ancien. Un broker
#               qui n'écoule plus sa file finit par saturer le disque
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_centreon_retention.sh -m <volume|fichiers|age>
#               [-d <repertoire>] [-s <taille_mini>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_DEFAUT="/var/lib/centreon-broker"

mode="volume"
repertoire=""
taille_mini=1024
seuil_warning=""
seuil_critical=""
libelle="Rétention broker"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        volume   volume total des fichiers de rétention, en Mo (défaut)
        fichiers nombre de fichiers de rétention et de fichiers non traités
        age      âge du plus ancien fichier de rétention, en heures
  -d  Répertoire du broker (défaut ${REPERTOIRE_DEFAUT})
  -s  Taille minimale en octets pour qu'un fichier compte (défaut 1024)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

À exécuter sur le serveur central ou un poller.
AIDE
}

while getopts "m:d:s:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        d) repertoire="$OPTARG" ;;
        s) taille_mini="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$repertoire" ]] && repertoire="$REPERTOIRE_DEFAUT"
[[ ! -d "$repertoire" ]] && { echo "UNKNOWN - ${libelle} : ${repertoire} introuvable"; exit $UNKNOWN; }
[[ ! -r "$repertoire" ]] && { echo "UNKNOWN - ${libelle} : ${repertoire} illisible (droits insuffisants)"; exit $UNKNOWN; }

# Broker maintient en permanence des .unprocessed de quelques octets qui ne sont
# pas des files en souffrance : seuls les fichiers réellement volumineux comptent
fichiers=$(timeout "$delai" find "$repertoire" -maxdepth 1 -type f \
    \( -name '*.queue.*' -o -name '*.unprocessed*' -o -name '*.memory.*' \) \
    -size +"${taille_mini}"c 2>/dev/null)
if [[ -z "$fichiers" ]]; then
    nombre=0
    non_traites=0
else
    nombre=$(echo "$fichiers" | grep -c .)
    non_traites=$(echo "$fichiers" | grep -c 'unprocessed')
fi

case "$mode" in
    volume)
        [[ -z "$seuil_warning"  ]] && seuil_warning=100
        [[ -z "$seuil_critical" ]] && seuil_critical=500
        if [[ "$nombre" -eq 0 ]]; then
            echo "OK - ${libelle} : aucun fichier de rétention | 'volume'=0MB;${seuil_warning};${seuil_critical};0 'fichiers'=0;;;0"
            exit $OK
        fi
        octets=$(echo "$fichiers" | xargs -r stat -c %s 2>/dev/null | awk '{ somme += $1 } END { print somme+0 }')
        mo=$(awk -v o="${octets:-0}" 'BEGIN{ printf "%.1f", o/1048576 }')
        perfdata="'volume'=${mo}MB;${seuil_warning};${seuil_critical};0 'fichiers'=${nombre};;;0 'non_traites'=${non_traites};;;0"

        if awk -v v="$mo" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${mo} Mo accumulés dans ${nombre} fichier(s) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$mo" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${mo} Mo accumulés dans ${nombre} fichier(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${mo} Mo dans ${nombre} fichier(s) | ${perfdata}"
        exit $OK
        ;;

    fichiers)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        perfdata="'non_traites'=${non_traites};${seuil_warning};${seuil_critical};0 'fichiers'=${nombre};;;0"
        # Un .unprocessed signale des événements que le broker n'a pas su relire
        if [[ "$non_traites" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${non_traites} fichier(s) non traité(s) sur ${nombre} | ${perfdata}"; exit $CRITICAL
        elif [[ "$non_traites" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${non_traites} fichier(s) non traité(s) sur ${nombre} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} fichier(s), aucun non traité | ${perfdata}"
        exit $OK
        ;;

    age)
        [[ -z "$seuil_warning"  ]] && seuil_warning=6
        [[ -z "$seuil_critical" ]] && seuil_critical=24
        if [[ "$nombre" -eq 0 ]]; then
            echo "OK - ${libelle} : aucun fichier de rétention | 'age_heures'=0;${seuil_warning};${seuil_critical};0"
            exit $OK
        fi
        plus_ancien=$(echo "$fichiers" | xargs -r stat -c %Y 2>/dev/null | sort -n | head -1)
        [[ -z "$plus_ancien" ]] && { echo "UNKNOWN - ${libelle} : dates illisibles"; exit $UNKNOWN; }
        heures=$(( ($(date +%s) - plus_ancien) / 3600 ))
        perfdata="'age_heures'=${heures};${seuil_warning};${seuil_critical};0 'fichiers'=${nombre};;;0"

        if [[ "$heures" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : plus ancien fichier vieux de ${heures}h, la file ne s'écoule plus | ${perfdata}"; exit $CRITICAL
        elif [[ "$heures" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : plus ancien fichier vieux de ${heures}h | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : plus ancien fichier vieux de ${heures}h | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (volume, fichiers, age)"
        exit $UNKNOWN
        ;;
esac
