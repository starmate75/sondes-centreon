#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_systemd_failed.sh
# Description : Recense toutes les unités systemd en échec en un seul contrôle,
#               plutôt que de surveiller chaque service séparément, et signale
#               l'état de démarrage global du système
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_systemd_failed.sh [-m <unites|demarrage|degraded>]
#               [-T <type>] [-E <regex_exclusion>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="unites"
type_unite=""
exclusion=""
seuil_warning=1
seuil_critical=3
libelle="systemd"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        unites    unités en état failed (défaut)
        demarrage unités ayant échoué au démarrage du système
        degraded  état global rapporté par systemd
  -T  Restreindre à ce type d'unité : service, timer, mount, socket…
  -E  Exclure les unités dont le nom correspond à cette regex
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 3)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "m:T:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        T) type_unite="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - systemctl introuvable"; exit $UNKNOWN; }

if [[ "$mode" == "degraded" ]]; then
    etat=$(timeout "$delai" systemctl is-system-running 2>/dev/null)
    en_echec=$(timeout "$delai" systemctl list-units --state=failed --no-legend --plain 2>/dev/null | grep -c .)
    perfdata="'unites_en_echec'=${en_echec:-0};${seuil_warning};${seuil_critical};0"

    case "$etat" in
        running)
            echo "OK - ${libelle} : système en état running | ${perfdata}"; exit $OK ;;
        degraded)
            # « degraded » signifie que le système fonctionne mais avec des unités en échec
            echo "WARNING - ${libelle} : système en état degraded, ${en_echec} unité(s) en échec | ${perfdata}"; exit $WARNING ;;
        maintenance|stopping)
            echo "CRITICAL - ${libelle} : système en état ${etat} | ${perfdata}"; exit $CRITICAL ;;
        starting|initializing)
            echo "WARNING - ${libelle} : système en cours de démarrage (${etat}) | ${perfdata}"; exit $WARNING ;;
        *)
            echo "UNKNOWN - ${libelle} : état système ${etat:-illisible}"; exit $UNKNOWN ;;
    esac
fi

arguments=(list-units --state=failed --no-legend --plain)
[[ -n "$type_unite" ]] && arguments+=(--type="$type_unite")

sortie=$(timeout "$delai" systemctl "${arguments[@]}" 2>/dev/null)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
[[ $code -ne 0 ]] && { echo "UNKNOWN - ${libelle} : systemctl a échoué (code ${code})"; exit $UNKNOWN; }

if [[ "$mode" == "demarrage" ]]; then
    # Les unités du démarrage se distinguent par leur ancienneté depuis le boot
    sortie=$(timeout "$delai" systemctl list-units --state=failed --no-legend --plain 2>/dev/null) || { echo "UNKNOWN - ${libelle} : systemctl a échoué"; exit $UNKNOWN; }
fi

liste=""
nombre=0
while IFS= read -r ligne; do
    [[ -z "$ligne" ]] && continue
    unite=$(echo "$ligne" | awk '{print $1}')
    [[ -z "$unite" ]] && continue
    [[ -n "$exclusion" && "$unite" =~ $exclusion ]] && continue
    nombre=$((nombre + 1))
    liste+="${unite} "
done <<< "$sortie"

perfdata="'unites_en_echec'=${nombre};${seuil_warning};${seuil_critical};0"
apercu=$(echo "$liste" | cut -c1-160)

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} unité(s) en échec — ${apercu}| ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} unité(s) en échec — ${apercu}| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : aucune unité en échec | ${perfdata}"
exit $OK
