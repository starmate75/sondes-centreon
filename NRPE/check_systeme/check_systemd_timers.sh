#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_systemd_timers.sh
# Description : Vérifie que les minuteries systemd font leur travail : dernière
#               exécution trop ancienne, service associé en échec et minuteries
#               attendues absentes
# Date        : 2026-12-22
# Version     : 1.1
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
        fraicheur minuteries calendaires dont une exécution attendue a été
                  manquée, ou dont le service est resté bloqué (défaut)
        echecs    minuteries dont le service associé est en échec
        presence  vérifie qu'une minuterie précise est active (-n obligatoire)
  -n  Nom de la minuterie ciblée
  -H  Tolérance en heures au-delà de l'exécution attendue (défaut 6)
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
        prochaine=$(timeout 10 systemctl show "$minuterie" -p NextElapseUSecRealtime --value 2>/dev/null)
        echo "OK - ${libelle} : ${minuterie} active | 'active'=1;;;0;1"
        exit $OK
    fi
    if ! timeout 10 systemctl list-unit-files 2>/dev/null | grep -q "^${minuterie}"; then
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
        etat=$(timeout 10 systemctl is-failed "$service" 2>/dev/null)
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

[[ "$heures" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Tolérance invalide (-H) : ${heures}"; exit $UNKNOWN; }
if ! LC_ALL=C timeout "$delai" systemd-analyze calendar --base-time=2026-01-01 daily >/dev/null 2>&1; then
    echo "UNKNOWN - ${libelle} : systemd-analyze calendar --base-time indisponible (systemd 246 ou plus requis)"
    exit $UNKNOWN
fi

# Première échéance qui suit l'instant $1 (époque), toutes expressions
# OnCalendar de la minuterie $2 confondues ; vide si elle n'en a aucune
echeance_suivante() {
    local expression date_echeance epoque retenue=""
    while IFS= read -r expression; do
        [[ -z "$expression" ]] && continue
        date_echeance=$(LC_ALL=C timeout "$delai" systemd-analyze calendar --base-time="@$1" "$expression" 2>/dev/null \
                        | sed -nE 's/^ *Next elapse: *(.+)$/\1/p' | head -1)
        epoque=$(LC_ALL=C date -d "$date_echeance" +%s 2>/dev/null) || continue
        [[ -z "$date_echeance" ]] && continue
        [[ -z "$retenue" || "$epoque" -lt "$retenue" ]] && retenue=$epoque
    done < <(sed -nE 's/^TimersCalendar=\{ OnCalendar=(.*) ; next_elapse=.*$/\1/p' <<< "$2")
    echo "$retenue"
}

total=0; controlees=0; en_retard=""
maintenant=$(date +%s)
while IFS= read -r ligne; do
    [[ -z "$ligne" ]] && continue
    unite=$(echo "$ligne" | grep -oE '[a-zA-Z0-9@._-]+\.timer' | head -1)
    [[ -z "$unite" ]] && continue
    [[ -n "$minuterie" && "$unite" != *"$minuterie"* ]] && continue
    total=$((total + 1))

    # NextElapse d'une minuterie active est toujours dans le futur : le comparer à
    # maintenant ne détecte rien. L'exécution attendue est celle qui suit le dernier
    # déclenchement, ou l'activation si la machine était éteinte entre-temps
    proprietes=$(LC_ALL=C timeout "$delai" systemctl show "$unite" -p ActiveState,ActiveEnterTimestamp,LastTriggerUSec,TimersCalendar,RandomizedDelayUSec 2>/dev/null)
    grep -q '^ActiveState=active$' <<< "$proprietes" || continue
    reference=0
    for propriete in LastTriggerUSec ActiveEnterTimestamp; do
        valeur=$(sed -n "s/^${propriete}=//p" <<< "$proprietes")
        [[ -z "$valeur" || "$valeur" == "n/a" ]] && continue
        instant=$(LC_ALL=C date -d "$valeur" +%s 2>/dev/null) || continue
        [[ "$instant" -gt "$reference" ]] && reference=$instant
    done
    [[ "$reference" -eq 0 ]] && continue

    echeance=$(echeance_suivante "$reference" "$proprietes")
    # Sans expression calendaire, la minuterie est monotone (relative au démarrage)
    [[ -z "$echeance" ]] && continue
    # Délai aléatoire (« 1h 40min », « infinity »…) toléré en plus de -H
    alea=$(sed -n 's/^RandomizedDelayUSec=//p' <<< "$proprietes")
    alea=$(LC_ALL=C systemd-analyze timespan "${alea:-0}" 2>/dev/null | sed -nE 's/^ *μs: *([0-9]+)$/\1/p')
    controlees=$((controlees + 1))
    retard=$((maintenant - echeance - ${alea:-0} / 1000000))
    [[ "$retard" -ge $((heures * 3600)) ]] && en_retard+="${unite}($((retard / 3600))h_de_retard) "
done <<< "$sortie"

nombre=$(echo "$en_retard" | wc -w)
perfdata="'minuteries_en_retard'=${nombre};${seuil_warning};${seuil_critical};0 'minuteries'=${total};;;0 'minuteries_calendaires'=${controlees};;;0"

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${total} minuterie(s) n'ayant pas tourné à l'heure — $(echo "$en_retard" | cut -c1-150)| ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${total} minuterie(s) n'ayant pas tourné à l'heure — $(echo "$en_retard" | cut -c1-150)| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${total} minuterie(s) dont ${controlees} calendaire(s), toutes à l'heure | ${perfdata}"
exit $OK
