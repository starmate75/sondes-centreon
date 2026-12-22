#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_derive_horloge.sh
# Description : Compare l'horloge système à ses références : écart avec la source
#               de temps, écart avec l'horloge matérielle et état de la
#               synchronisation. Une horloge qui dérive fausse journaux et
#               authentification Kerberos
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_derive_horloge.sh [-m <source|materielle|synchronisation>]
#               [-w <secondes>] [-c <secondes>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="source"
seuil_warning=""
seuil_critical=""
libelle="Horloge"
delai=8

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        source          écart avec la source de temps, en secondes (défaut)
        materielle      écart entre horloge système et horloge matérielle
        synchronisation le service de temps synchronise effectivement
  -w  Seuil warning en secondes
  -c  Seuil critical en secondes
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

Prend en charge chrony, systemd-timesyncd et ntpd.
AIDE
}

while getopts "m:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Identifie le service de temps réellement en place
service_temps=""
if command -v chronyc >/dev/null 2>&1 && systemctl is-active chrony chronyd >/dev/null 2>&1; then
    service_temps="chrony"
elif command -v timedatectl >/dev/null 2>&1 && systemctl is-active systemd-timesyncd >/dev/null 2>&1; then
    service_temps="timesyncd"
elif command -v ntpq >/dev/null 2>&1; then
    service_temps="ntpd"
elif command -v timedatectl >/dev/null 2>&1; then
    service_temps="timedatectl"
fi

case "$mode" in
    materielle)
        [[ -z "$seuil_warning"  ]] && seuil_warning=5
        [[ -z "$seuil_critical" ]] && seuil_critical=30
        command -v hwclock >/dev/null 2>&1 || { echo "UNKNOWN - hwclock introuvable"; exit $UNKNOWN; }
        sortie=$(timeout "$delai" sudo -n hwclock --compare 2>/dev/null | tail -1)
        if [[ -z "$sortie" ]]; then
            # --compare n'existe pas partout : on compare les deux dates à la main
            date_materielle=$(timeout "$delai" sudo -n hwclock -r 2>/dev/null)
            if [[ -z "$date_materielle" ]]; then
                echo "UNKNOWN - ${libelle} : horloge matérielle illisible (droits root nécessaires)"
                exit $UNKNOWN
            fi
            horodatage_materiel=$(date -d "$date_materielle" +%s 2>/dev/null)
            [[ -z "$horodatage_materiel" ]] && { echo "UNKNOWN - ${libelle} : date matérielle illisible"; exit $UNKNOWN; }
            ecart=$(( $(date +%s) - horodatage_materiel ))
        else
            ecart=$(echo "$sortie" | awk '{ printf "%.0f", $3 }')
        fi
        ecart_absolu=${ecart#-}
        perfdata="'ecart_materiel'=${ecart}s;${seuil_warning};${seuil_critical};0"

        if [[ "$ecart_absolu" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${ecart}s d'écart avec l'horloge matérielle | ${perfdata}"; exit $CRITICAL
        elif [[ "$ecart_absolu" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${ecart}s d'écart avec l'horloge matérielle | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${ecart}s d'écart avec l'horloge matérielle | ${perfdata}"
        exit $OK
        ;;

    synchronisation)
        case "$service_temps" in
            chrony)
                sortie=$(timeout "$delai" chronyc tracking 2>/dev/null)
                source=$(echo "$sortie" | grep -m1 'Reference ID' | sed 's/.*: *//')
                if echo "$source" | grep -qiE '^00000000|unsynchronised'; then
                    echo "CRITICAL - ${libelle} : chrony non synchronisé | 'synchronise'=0;;;0;1"
                    exit $CRITICAL
                fi
                strate=$(echo "$sortie" | grep -m1 'Stratum' | grep -oE '[0-9]+')
                echo "OK - ${libelle} : chrony synchronisé sur ${source}, strate ${strate:-?} | 'synchronise'=1;;;0;1 'strate'=${strate:-0};;;0"
                exit $OK
                ;;
            timesyncd|timedatectl)
                sortie=$(timeout "$delai" timedatectl show 2>/dev/null)
                synchronise=$(echo "$sortie" | grep -m1 '^NTPSynchronized=' | cut -d= -f2)
                actif=$(echo "$sortie" | grep -m1 '^NTP=' | cut -d= -f2)
                if [[ "$actif" != "yes" ]]; then
                    echo "CRITICAL - ${libelle} : synchronisation NTP désactivée | 'synchronise'=0;;;0;1"
                    exit $CRITICAL
                fi
                if [[ "$synchronise" != "yes" ]]; then
                    echo "WARNING - ${libelle} : NTP actif mais pas encore synchronisé | 'synchronise'=0;;;0;1"
                    exit $WARNING
                fi
                echo "OK - ${libelle} : horloge synchronisée par NTP | 'synchronise'=1;;;0;1"
                exit $OK
                ;;
            ntpd)
                sortie=$(timeout "$delai" ntpq -pn 2>/dev/null)
                # L'astérisque en tête de ligne désigne la source retenue
                if echo "$sortie" | grep -q '^\*'; then
                    source=$(echo "$sortie" | grep -m1 '^\*' | awk '{print $1}' | tr -d '*')
                    echo "OK - ${libelle} : ntpd synchronisé sur ${source} | 'synchronise'=1;;;0;1"
                    exit $OK
                fi
                echo "CRITICAL - ${libelle} : ntpd sans source retenue | 'synchronise'=0;;;0;1"
                exit $CRITICAL
                ;;
            *)
                echo "UNKNOWN - ${libelle} : aucun service de temps identifié"
                exit $UNKNOWN
                ;;
        esac
        ;;

    source)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        ecart=""
        case "$service_temps" in
            chrony)
                ecart=$(timeout "$delai" chronyc tracking 2>/dev/null | grep -m1 'System time' | awk '{print $4}')
                sens=$(timeout "$delai" chronyc tracking 2>/dev/null | grep -m1 'System time' | awk '{print $6}')
                [[ "$sens" == "slow" ]] && ecart="-${ecart}"
                ;;
            timesyncd|timedatectl)
                # timesyncd ne publie pas d'écart : on interroge la source directement
                if command -v ntpdate >/dev/null 2>&1; then
                    serveur=$(timeout "$delai" timedatectl show-timesync 2>/dev/null | grep -m1 '^ServerName=' | cut -d= -f2)
                    [[ -z "$serveur" ]] && serveur="pool.ntp.org"
                    ecart=$(timeout "$delai" ntpdate -q "$serveur" 2>/dev/null | grep -oE 'offset [-0-9.]+' | tail -1 | awk '{print $2}')
                fi
                ;;
            ntpd)
                ecart=$(timeout "$delai" ntpq -pn 2>/dev/null | grep -m1 '^\*' | awk '{ printf "%.6f", $9/1000 }')
                ;;
        esac

        if [[ -z "$ecart" ]]; then
            echo "UNKNOWN - ${libelle} : écart avec la source non mesurable (service ${service_temps:-inconnu})"
            exit $UNKNOWN
        fi

        absolu=$(awk -v e="$ecart" 'BEGIN{ printf "%.6f", (e < 0 ? -e : e) }')
        perfdata="'ecart'=${ecart}s;${seuil_warning};${seuil_critical};0"

        if awk -v v="$absolu" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${ecart}s d'écart avec la source de temps | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$absolu" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${ecart}s d'écart avec la source de temps | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${ecart}s d'écart avec la source de temps (${service_temps}) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (source, materielle, synchronisation)"
        exit $UNKNOWN
        ;;
esac
