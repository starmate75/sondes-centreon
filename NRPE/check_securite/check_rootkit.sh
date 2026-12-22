#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rootkit.sh
# Description : Exploite le dernier rapport de rkhunter ou chkrootkit sans
#               relancer d'analyse : alertes en cours, fraîcheur du rapport et
#               dérive de la base d'empreintes
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_rootkit.sh [-m <alertes|fraicheur>] [-o <outil>]
#               [-f <journal>] [-j <jours>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly JOURNAL_RKHUNTER="/var/log/rkhunter.log"

mode="alertes"
outil=""
journal=""
jours=7
seuil_warning=1
seuil_critical=1
libelle="Rootkit"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        alertes   alertes du dernier rapport (défaut)
        fraicheur ancienneté du dernier rapport, en jours
  -o  Outil : rkhunter ou chkrootkit (détecté par défaut)
  -f  Journal à analyser si l'emplacement est personnalisé
  -j  Ancienneté maximale acceptable du rapport, en jours (défaut 7)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

La sonde ne lance aucune analyse : elle lit le rapport produit par la tâche
planifiée, une analyse complète étant bien trop longue pour un contrôle.
AIDE
}

while getopts "m:o:f:j:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        o) outil="$OPTARG" ;;
        f) journal="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if [[ -z "$outil" ]]; then
    if command -v rkhunter >/dev/null 2>&1; then outil="rkhunter"
    elif command -v chkrootkit >/dev/null 2>&1; then outil="chkrootkit"
    else
        echo "UNKNOWN - ${libelle} : ni rkhunter ni chkrootkit installés"
        exit $UNKNOWN
    fi
fi

if [[ -z "$journal" ]]; then
    case "$outil" in
        rkhunter)   journal="$JOURNAL_RKHUNTER" ;;
        chkrootkit) journal=$(ls -1t /var/log/chkrootkit/log.today /var/log/chkrootkit.log 2>/dev/null | head -1) ;;
    esac
fi

[[ -z "$journal" || ! -f "$journal" ]] && { echo "UNKNOWN - ${libelle} : aucun rapport ${outil} trouvé (${journal:-emplacement inconnu})"; exit $UNKNOWN; }
[[ ! -r "$journal" ]] && { echo "UNKNOWN - ${libelle} : ${journal} illisible (droits root nécessaires)"; exit $UNKNOWN; }

age_jours=$(( ($(date +%s) - $(stat -c %Y "$journal" 2>/dev/null)) / 86400 ))

if [[ "$mode" == "fraicheur" ]]; then
    perfdata="'age_rapport'=${age_jours}j;${jours};$((jours * 2));0"
    # Un rapport figé signale une analyse planifiée qui ne tourne plus
    if [[ "$age_jours" -ge $((jours * 2)) ]]; then
        echo "CRITICAL - ${libelle} : dernier rapport ${outil} vieux de ${age_jours} jour(s) | ${perfdata}"; exit $CRITICAL
    elif [[ "$age_jours" -ge "$jours" ]]; then
        echo "WARNING - ${libelle} : dernier rapport ${outil} vieux de ${age_jours} jour(s) | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : rapport ${outil} vieux de ${age_jours} jour(s) | ${perfdata}"
    exit $OK
fi

if [[ "$mode" != "alertes" ]]; then
    echo "UNKNOWN - Mode inconnu : ${mode} (alertes, fraicheur)"
    exit $UNKNOWN
fi

if [[ "$outil" == "rkhunter" ]]; then
    # rkhunter journalise plusieurs analyses : on ne lit que la dernière
    derniere=$(timeout "$delai" awk '/Running Rootkit Hunter/ { derniere = NR } END { print derniere+0 }' "$journal")
    contenu=$(tail -n +"${derniere:-1}" "$journal")
    alertes=$(echo "$contenu" | grep -cE '\[ Warning \]')
    detail=$(echo "$contenu" | grep -E '\[ Warning \]' | head -3 | sed 's/^\[[^]]*\] *//' | awk '{ printf "%s%s", (NR > 1 ? " / " : ""), $0 }' | cut -c1-150)
else
    contenu=$(cat "$journal")
    alertes=$(echo "$contenu" | grep -ciE 'INFECTED|Vulnerable but disabled')
    detail=$(echo "$contenu" | grep -iE 'INFECTED' | head -3 | awk '{ printf "%s%s", (NR > 1 ? " / " : ""), $0 }' | cut -c1-150)
fi

perfdata="'alertes'=${alertes};${seuil_warning};${seuil_critical};0 'age_rapport'=${age_jours}j;;;0"

if [[ "${alertes:-0}" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${alertes} alerte(s) ${outil} — ${detail} | ${perfdata}"; exit $CRITICAL
elif [[ "${alertes:-0}" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${alertes} alerte(s) ${outil} — ${detail} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : aucune alerte ${outil}, rapport vieux de ${age_jours} jour(s) | ${perfdata}"
exit $OK
