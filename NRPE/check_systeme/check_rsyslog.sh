#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rsyslog.sh
# Description : Vérifie que rsyslog accepte sa configuration, écrit réellement,
#               et n'accumule pas de messages en attente d'un serveur distant
#               injoignable
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rsyslog.sh [-w <n>] [-c <n>] [-d <valeur>]
#               [-F <valeur>] [-T] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand le serveur de journaux central ne répond plus, rsyslog suspend l'envoi
# et garde les messages en file, s'il a été réglé pour cela ; sinon il les
# jette. Dans les deux cas, le service est « active ».
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - service arrêté, ou configuration refusée → CRITICAL
#   - message témoin non retrouvé dans le journal en 5 s → CRITICAL
#   - file d'attente sur disque ≥ -w / -c Mo (défaut 10 / 500)
#   - envoi distant suspendu dans la dernière heure → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Sans écriture locale, tout part au serveur central :
#   ./check_rsyslog.sh -T -w 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_rsyslog]=/usr/bin/sudo /usr/lib/nagios/plugins/check_rsyslog.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=10
seuil_critical=500
dossier=""
fichier=""
sans_temoin=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  File d'attente sur disque avant WARNING, en Mo (défaut 10)
  -c  File d'attente sur disque avant CRITICAL, en Mo (défaut 500)
  -d  Répertoire des files (défaut : workDirectory de la configuration)
  -F  Journal où chercher le message témoin (défaut /var/log/syslog ou
      /var/log/messages)
  -T  Ne pas écrire de message témoin
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:d:F:Tt:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) dossier="$OPTARG" ;;
        F) fichier="$OPTARG" ;;
        T) sans_temoin=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in rsyslogd logger timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Rsyslog"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

exiger_root
systemctl is-active --quiet rsyslog || { signaler $CRITICAL "service rsyslog arrêté"; conclure ""; }
verdict=$(timeout "$delai" rsyslogd -N1 2>&1 </dev/null); code_retour=$?
(( code_retour == 0 )) || signaler $CRITICAL "configuration refusée : $(grep -iE 'error' <<< "$verdict" | head -1 | sed 's/^rsyslogd: *//' | cut -c1-160)"
if (( sans_temoin == 0 )); then
    if [[ -z "$fichier" ]]; then for candidat in /var/log/syslog /var/log/messages; do [[ -f "$candidat" ]] && fichier=$candidat; done; fi
    [[ -r "$fichier" ]] || { echo "UNKNOWN - ${prefixe} : journal ${fichier:-système} introuvable, préciser -F ou -T"; exit $UNKNOWN; }
    temoin="temoin-centreon-$$-$(date +%s)"
    logger -t check_rsyslog -p user.notice "$temoin"
    trouve=0
    for _ in 1 2 3 4 5 6 7 8 9 10; do tail -c 200000 "$fichier" | grep -qF "$temoin" && { trouve=1; break; }; sleep 0.5; done
    (( trouve == 1 )) || signaler $CRITICAL "message témoin absent de ${fichier} après 5 s, rsyslog n'écrit plus"
fi
if [[ -z "$dossier" ]]; then dossier=$(grep -rhoiE '(workDirectory="[^"]+"|^\$WorkDirectory +[^ ]+)' /etc/rsyslog.conf /etc/rsyslog.d 2>/dev/null | head -1 | sed -E 's/^[^"]*"([^"]+)".*/\1/; s/^\$WorkDirectory +//I'); fi
dossier=${dossier:-/var/spool/rsyslog}; attente=0
[[ -d "$dossier" ]] && attente=$(find "$dossier" -maxdepth 1 -type f -regextype posix-extended -regex '.*\.[0-9]{8}$' -printf '%s\n' 2>/dev/null | awk '{ s += $1 } END { printf "%d", s / 1048576 }')
comparer "${attente:-0}" "$seuil_warning" "$seuil_critical" "${attente} Mo de messages en attente d'envoi"
suspendu=$(journalctl -u rsyslog --since '-1 hour' --no-pager -o cat 2>/dev/null | grep -iE "suspended|cannot connect|could not connect" | grep -viE 'resumed' | tail -1)
repris=$(journalctl -u rsyslog --since '-1 hour' --no-pager -o cat 2>/dev/null | grep -iE "suspended|cannot connect|resumed" | tail -1)
[[ -n "$suspendu" && ! "$repris" =~ [Rr]esumed ]] && signaler $WARNING "envoi distant suspendu : $(cut -c1-140 <<< "$suspendu")"
mesure file_attente "${attente:-0}" "Mo" "$seuil_warning" "$seuil_critical"
mesure anomalies "${#problemes[@]}" "" 1
conclure "configuration valide$( (( sans_temoin == 0 )) && echo ", écriture vérifiée dans ${fichier}"), ${attente:-0} Mo en attente"
