#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_systemd_timers.sh
# Description : Vérifie que les minuteries systemd font leur travail : dernière
#               exécution trop ancienne, service associé en échec et minuteries
#               attendues absentes
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_systemd_timers.sh [-m <fraicheur|echecs|presence>]
#               [-n <minuterie>] [-H <heures>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="fraicheur"
minuterie=""
heures=6
seuil_warning=1
seuil_critical=1
libelle="Minuteries systemd"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        fraicheur minuteries dont l'échéance prévue est dépassée (défaut)
        echecs    minuteries dont le service associé est en échec
        presence  vérifie qu'une minuterie précise est active (-n obligatoire)
  -n  Nom de la minuterie ciblée
  -H  Tolérance en heures au-delà de l'échéance prévue (défaut 6)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "m:n:H:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) minuterie="$OPTARG" ;;
        H) heures="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - systemctl introuvable"; exit $UNKNOWN; }

if [[ "$mode" == "presence" ]]; then
    [[ -z "$minuterie" ]] && { echo "UNKNOWN - Nom de minuterie manquant (-n)"; exit $UNKNOWN; }
    [[ "$minuterie" != *.timer ]] && minuterie="${minuterie}.timer"
    etat=$(timeout "$delai" systemctl is-active "$minuterie" 2>/dev/null)
    if [[ "$etat" == "active" ]]; then
        prochaine=$(systemctl show "$minuterie" -p NextElapseUSecRealtime --value 2>/dev/null)
        echo "OK - ${libelle} : ${minuterie} active | 'active'=1;;;0;1"
        exit $OK
    fi
    if ! systemctl list-unit-files 2>/dev/null | grep -q "^${minuterie}"; then
        echo "CRITICAL - ${libelle} : ${minuterie} n'existe pas | 'active'=0;;;0;1"
        exit $CRITICAL
    fi
    echo "CRITICAL - ${libelle} : ${minuterie} ${etat:-inactive} | 'active'=0;;;0;1"
    exit $CRITICAL
fi

sortie=$(timeout "$delai" systemctl list-timers --all --no-legend --no-pager 2>/dev/null)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
[[ -z "$sortie" ]] && { echo "UNKNOWN - ${libelle} : aucune minuterie déclarée"; exit $UNKNOWN; }

if [[ "$mode" == "echecs" ]]; then
    total=0; en_echec=""
    while IFS= read -r ligne; do
        [[ -z "$ligne" ]] && continue
        unite=$(echo "$ligne" | grep -oE '[a-zA-Z0-9@._-]+\.timer' | head -1)
        [[ -z "$unite" ]] && continue
        [[ -n "$minuterie" && "$unite" != *"$minuterie"* ]] && continue
        total=$((total + 1))
        service="${unite%.timer}.service"
        etat=$(systemctl is-failed "$service" 2>/dev/null)
        [[ "$etat" == "failed" ]] && en_echec+="${service} "
    done <<< "$sortie"

    nombre=$(echo "$en_echec" | wc -w)
    perfdata="'services_en_echec'=${nombre};${seuil_warning};${seuil_critical};0 'minuteries'=${total};;;0"
    if [[ "$nombre" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${nombre}/${total} service(s) de minuterie en échec — $(echo "$en_echec" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
    elif [[ "$nombre" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${nombre}/${total} service(s) de minuterie en échec — $(echo "$en_echec" | cut -c1-150)| ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${total} minuterie(s), aucun service en échec | ${perfdata}"
    exit $OK
fi

[[ "$mode" != "fraicheur" ]] && { echo "UNKNOWN - Mode inconnu : ${mode} (fraicheur, echecs, presence)"; exit $UNKNOWN; }

total=0; en_retard=""
maintenant=$(date +%s)
while IFS= read -r ligne; do
    [[ -z "$ligne" ]] && continue
    unite=$(echo "$ligne" | grep -oE '[a-zA-Z0-9@._-]+\.timer' | head -1)
    [[ -z "$unite" ]] && continue
    [[ -n "$minuterie" && "$unite" != *"$minuterie"* ]] && continue
    total=$((total + 1))

    # Comparer la dernière exécution à un seuil fixe ferait passer pour en retard
    # toute minuterie hebdomadaire ou mensuelle : c'est l'échéance PRÉVUE qui fait foi
    prochaine=$(systemctl show "$unite" -p NextElapseUSecRealtime --value 2>/dev/null)
    if [[ -z "$prochaine" || "$prochaine" == "n/a" || "$prochaine" == "0" ]]; then
        # Sans échéance calendaire, la minuterie est monotone (relative au démarrage)
        continue
    fi
    echeance=$(date -d "$prochaine" +%s 2>/dev/null)
    [[ -z "$echeance" ]] && continue
    retard=$(( (maintenant - echeance) / 3600 ))
    [[ "$retard" -ge "$heures" ]] && en_retard+="${unite}(${retard}h de retard) "
done <<< "$sortie"

nombre=$(echo "$en_retard" | wc -w)
perfdata="'minuteries_en_retard'=${nombre};${seuil_warning};${seuil_critical};0 'minuteries'=${total};;;0"

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${total} minuterie(s) au-delà de leur échéance — $(echo "$en_retard" | cut -c1-150)| ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${total} minuterie(s) au-delà de leur échéance — $(echo "$en_retard" | cut -c1-150)| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${total} minuterie(s), toutes dans les temps | ${perfdata}"
exit $OK
