#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_journald.sh
# Description : Vérifie que systemd-journald conserve réellement les journaux :
#               service actif, stockage persistant, rétention effective en
#               jours, messages perdus par limitation de débit (rate-limit)
#               ou non transmis à syslog, et fichiers journaux corrompus
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_journald.sh [-w <jours>] [-c <jours>] [-p <minutes>]
#               [-s <supprimés_warn>] [-S <supprimés_crit>] [-y <syslog_warn>]
#               [-V] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'occupation disque du journal ne dit rien : journald s'arrête de lui-même
# à son plafond (SystemMaxUse) et fait tourner ses fichiers. Ce qui se dégrade
# en silence, c'est la PROFONDEUR d'historique : un service bavard qui écrit
# des centaines de lignes par seconde ramène la rétention de plusieurs
# semaines à quelques heures, et l'on découvre au moment d'un incident que
# les journaux de la veille n'existent plus. La sonde mesure donc l'âge de la
# plus ancienne entrée encore lisible.
#
# Contrôles :
#   - systemd-journald inactif                         → CRITICAL
#   - journal volatil (/run seulement, perdu au reboot) → WARNING (-V l'accepte)
#   - rétention sous -w / -c jours                      → WARNING / CRITICAL
#   - messages supprimés par le rate-limit sur -p min   → WARNING / CRITICAL (-s / -S)
#   - messages non transmis à syslog sur -p min         → WARNING si -y fourni
#     (sans relais syslog vers un serveur central, la copie syslog est
#     accessoire : compté en perfdata, sans alerte par défaut)
#   - fichiers corrompus remplacés sur -p min           → perfdata seule (arrêt brutal)
#
# Lire le journal système demande l'appartenance de l'utilisateur de l'agent
# (nagios, centreon-engine…) au groupe systemd-journal ou adm.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut (rétention 7 j / 2 j, rate-limit dès le premier message perdu) :
#   ./check_journald.sh
#
#   Hôte où une semaine de journaux suffit, relais syslog surveillé :
#   ./check_journald.sh -w 3 -c 1 -y 1
#
#   --- Intégration NRPE ---
#   command[check_journald]=/usr/lib/nagios/plugins/check_journald.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_journald
#
#   --- Intégration CMA ---
#   Commande Centreon :
#   /usr/lib/nagios/plugins/check_journald.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

retention_warning=7
retention_critical=2
periode=60
supprimes_warning=1
supprimes_critical=""
syslog_warning=""
volatil_accepte=0
libelle="Journald"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Rétention minimale en jours avant WARNING (défaut 7, vide pour désactiver)
  -c  Rétention minimale en jours avant CRITICAL (défaut 2, vide pour désactiver)
  -p  Fenêtre d'analyse des messages de journald, en minutes (défaut 60)
  -s  Messages supprimés par le rate-limit avant WARNING (défaut 1)
  -S  Messages supprimés par le rate-limit avant CRITICAL (défaut : aucun)
  -y  Messages non transmis à syslog avant WARNING (défaut : aucun)
  -V  Accepter un journal volatil (conteneur, machine sans /var/log/journal)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "w:c:p:s:S:y:Vl:t:h" opt; do
    case $opt in
        w) retention_warning="$OPTARG" ;;
        c) retention_critical="$OPTARG" ;;
        p) periode="$OPTARG" ;;
        s) supprimes_warning="$OPTARG" ;;
        S) supprimes_critical="$OPTARG" ;;
        y) syslog_warning="$OPTARG" ;;
        V) volatil_accepte=1 ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v journalctl >/dev/null 2>&1 || { echo "UNKNOWN - journalctl introuvable"; exit $UNKNOWN; }
[[ "$periode" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Fenêtre invalide (-p) : ${periode}"; exit $UNKNOWN; }

if [[ "$(timeout 10 systemctl is-active systemd-journald 2>/dev/null)" != "active" ]]; then
    echo "CRITICAL - ${libelle} : systemd-journald inactif"
    exit $CRITICAL
fi

machine=$(cat /etc/machine-id 2>/dev/null)
persistant=0
if [[ -n "$machine" && -f "/var/log/journal/${machine}/system.journal" ]]; then
    persistant=1
    fichier_systeme="/var/log/journal/${machine}/system.journal"
else
    fichier_systeme="/run/log/journal/${machine}/system.journal"
fi

# Sans droit de lecture, journalctl ne renvoie que le journal de l'utilisateur
# courant et la sonde conclurait à une rétention de quelques minutes
if [[ ! -r "$fichier_systeme" ]]; then
    echo "UNKNOWN - ${libelle} : journal système illisible par $(id -un) (groupe systemd-journal ou adm requis)"
    exit $UNKNOWN
fi

maintenant=$(date +%s)
premiere=$(timeout "$delai" journalctl -q --no-pager -o short-unix 2>/dev/null | head -1 | cut -d. -f1)
if [[ ! "$premiere" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - ${libelle} : impossible de lire la plus ancienne entrée du journal"
    exit $UNKNOWN
fi
retention_s=$((maintenant - premiere))
retention_j=$(LC_ALL=C awk -v s="$retention_s" 'BEGIN { printf "%.1f", s / 86400 }')

messages=$(timeout "$delai" journalctl -q --no-pager -o cat -u systemd-journald --since "-${periode}min" 2>/dev/null)
supprimes=$(grep -oE 'Suppressed [0-9]+ messages' <<< "$messages" | awk '{ s += $2 } END { print s + 0 }')
syslog_perdus=$(grep -oE 'Forwarding to syslog missed [0-9]+ messages' <<< "$messages" | awk '{ s += $5 } END { print s + 0 }')
corrompus=$(grep -c 'corrupted or uncleanly shut down' <<< "$messages")
bavards=$(grep -oE 'Suppressed [0-9]+ messages from [^ ]+' <<< "$messages" | awk '{ n[$5] += $2 } END { for (u in n) print n[u], u }' \
          | sort -rn | head -3 | awk '{ printf "%s%s (%s)", (NR > 1 ? ", " : ""), $2, $1 }')

perfdata="'retention_jours'=${retention_j}d;${retention_warning};${retention_critical};0"
perfdata+=" 'supprimes'=${supprimes};${supprimes_warning};${supprimes_critical};0"
perfdata+=" 'syslog_perdus'=${syslog_perdus};${syslog_warning};;0 'corrompus'=${corrompus};;;0 'persistant'=${persistant};;;0;1"

code=$OK
problemes=()

# Compare la rétention (en secondes) à un seuil en jours, décimales permises
sous_seuil() {
    [[ -z "$1" ]] && return 1
    LC_ALL=C awk -v s="$retention_s" -v j="$1" 'BEGIN { exit !(s < j * 86400) }'
}

if sous_seuil "$retention_critical"; then
    code=$CRITICAL; problemes+=("rétention ${retention_j} j < ${retention_critical} j")
elif sous_seuil "$retention_warning"; then
    code=$WARNING; problemes+=("rétention ${retention_j} j < ${retention_warning} j")
fi

if [[ -n "$supprimes_critical" ]] && (( supprimes >= supprimes_critical )); then
    code=$CRITICAL; problemes+=("${supprimes} message(s) supprimé(s) par le rate-limit en ${periode} min : ${bavards}")
elif [[ -n "$supprimes_warning" ]] && (( supprimes >= supprimes_warning )); then
    (( code < WARNING )) && code=$WARNING
    problemes+=("${supprimes} message(s) supprimé(s) par le rate-limit en ${periode} min : ${bavards}")
fi

if [[ -n "$syslog_warning" ]] && (( syslog_perdus >= syslog_warning )); then
    (( code < WARNING )) && code=$WARNING
    problemes+=("${syslog_perdus} message(s) non transmis à syslog en ${periode} min")
fi

if (( persistant == 0 && volatil_accepte == 0 )); then
    (( code < WARNING )) && code=$WARNING
    problemes+=("journal volatil (/run), perdu à chaque redémarrage")
fi

stockage="persistant"
(( persistant == 0 )) && stockage="volatil"

if (( code == OK )); then
    echo "OK - ${libelle} : ${retention_j} jour(s) d'historique, stockage ${stockage}, aucun message perdu en ${periode} min | ${perfdata}"
    exit $OK
fi

etiquette="WARNING"
(( code == CRITICAL )) && etiquette="CRITICAL"
detail=$(printf '%s / ' "${problemes[@]}")
echo "${etiquette} - ${libelle} : ${detail% / } | ${perfdata}"
exit $code
