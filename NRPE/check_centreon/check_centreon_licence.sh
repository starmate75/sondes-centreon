#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_centreon_licence.sh
# Description : Compare le nombre d'hôtes supervisés au volume licencié et
#               surveille l'échéance de la licence, pour anticiper un
#               dépassement contractuel avant qu'il ne bloque le déploiement
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_centreon_licence.sh -m <hotes|echeance> [-n <hotes_licencies>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="hotes"
hotes_licencies=""
seuil_warning=""
seuil_critical=""
libelle="Licence Centreon"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        hotes    hôtes supervisés rapportés au volume licencié (défaut)
        echeance jours restants avant expiration de la licence
  -n  Nombre d'hôtes couverts par le contrat (mode hotes, sinon lu dans la licence)
  -w  Seuil warning : pourcentage du volume (hotes) ou jours restants (echeance)
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

À exécuter sur le serveur central. Lecture seule sur la base Centreon.
AIDE
}

while getopts "m:n:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) hotes_licencies="$OPTARG" ;;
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

interroger() {
    timeout "$delai" "$client" -N -B -e "$1" 2>&1
}

case "$mode" in
    hotes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=90
        [[ -z "$seuil_critical" ]] && seuil_critical=100

        # Seuls les hôtes réels et activés consomment de la licence :
        # les modèles (host_register = '0') n'entrent pas dans le décompte
        supervises=$(interroger "SELECT COUNT(*) FROM centreon.host WHERE host_register = '1' AND host_activate = '1';")
        code=$?
        if [[ $code -ne 0 ]] || ! [[ "$supervises" =~ ^[0-9]+$ ]]; then
            echo "CRITICAL - ${libelle} : base Centreon inaccessible ($(echo "$supervises" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi

        if [[ -z "$hotes_licencies" ]]; then
            echo "UNKNOWN - ${libelle} : volume licencié inconnu, le préciser avec -n (${supervises} hôte(s) supervisés)"
            exit $UNKNOWN
        fi
        [[ "$hotes_licencies" -le 0 ]] && { echo "UNKNOWN - ${libelle} : volume licencié invalide (-n)"; exit $UNKNOWN; }

        taux=$(awk -v s="$supervises" -v l="$hotes_licencies" 'BEGIN{ printf "%.1f", s*100/l }')
        restants=$(( hotes_licencies - supervises ))
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'hotes_supervises'=${supervises};;;0;${hotes_licencies} 'hotes_restants'=${restants};;;0"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${supervises}/${hotes_licencies} hôtes (${taux}%), dépassement contractuel | ${perfdata}"
            exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${supervises}/${hotes_licencies} hôtes (${taux}%), ${restants} place(s) restante(s) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${supervises}/${hotes_licencies} hôtes (${taux}%), ${restants} place(s) restante(s) | ${perfdata}"
        exit $OK
        ;;

    echeance)
        [[ -z "$seuil_warning"  ]] && seuil_warning=60
        [[ -z "$seuil_critical" ]] && seuil_critical=15

        # L'édition open source n'a pas de licence : la sonde doit le dire sans alerter
        fichier=$(ls /etc/centreon/license.d/*.license 2>/dev/null | head -1)
        if [[ -z "$fichier" ]]; then
            echo "OK - ${libelle} : aucune licence déclarée (édition open source) | 'jours_restants'=99999;;;0"
            exit $OK
        fi
        [[ ! -r "$fichier" ]] && { echo "UNKNOWN - ${libelle} : ${fichier} illisible (droits insuffisants)"; exit $UNKNOWN; }

        fin=$(grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' "$fichier" | sort | tail -1)
        [[ -z "$fin" ]] && { echo "UNKNOWN - ${libelle} : date d'expiration introuvable dans ${fichier}"; exit $UNKNOWN; }
        horodatage=$(date -d "$fin" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${fin})"; exit $UNKNOWN; }
        jours=$(( (horodatage - $(date +%s)) / 86400 ))
        perfdata="'jours_restants'=${jours};${seuil_warning};${seuil_critical};0"

        if [[ "$jours" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : expire dans ${jours} jour(s), le ${fin} | ${perfdata}"; exit $CRITICAL
        elif [[ "$jours" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : expire dans ${jours} jour(s), le ${fin} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : expire dans ${jours} jour(s), le ${fin} | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (hotes, echeance)"
        exit $UNKNOWN
        ;;
esac
