#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nagios_core.sh
# Description : Surveille un serveur Nagios Core ou Naemon par son fichier
#               d'état : moteur figé, latence, contrôles en retard et réglages
#               coupés
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_nagios_core.sh [-f <valeur>] [-a <n>] [-A <n>] [-w <n>]
#               [-c <n>] [-r <n>] [-R <n>] [-m <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un Nagios bloqué laisse son interface web en place, avec tous les états figés
# au vert. Le fichier d'état porte la date de sa dernière écriture : c'est elle
# qui départage un moteur vivant d'une image arrêtée.
#
# Contrôles :
#   - Fichier d'état plus vieux que les seuils, ou processus disparu → CRITICAL
#   - Notifications ou contrôles actifs coupés pour tout le serveur → WARNING
#   - Latence moyenne des services
#   - Services en retard de plus de -m secondes sur leur prochain contrôle, en
#     part du total
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Fichier d'état placé ailleurs :
#   ./check_nagios_core.sh -f /srv/nagios/var/status.dat
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_nagios_core]=/usr/lib/nagios/plugins/check_nagios_core.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

statut=""
age_warn=60
age_crit=300
latence_warn=10
latence_crit=60
retard_warn=5
retard_crit=20
marge=300

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier status.dat (défaut : recherché aux emplacements habituels)
  -a  Âge du fichier d'état en secondes, WARNING (défaut 60)
  -A  Âge du fichier d'état en secondes, CRITICAL (défaut 300)
  -w  Latence moyenne des contrôles en secondes, WARNING (défaut 10)
  -c  Latence moyenne des contrôles en secondes, CRITICAL (défaut 60)
  -r  Services en retard sur leur prochain contrôle en %, WARNING (défaut 5)
  -R  Services en retard sur leur prochain contrôle en %, CRITICAL (défaut 20)
  -m  Retard toléré avant de compter un service en secondes (défaut 300)
AIDE
}

while getopts "f:a:A:w:c:r:R:m:h" opt; do
    case $opt in
        f) statut="$OPTARG" ;;
        a) age_warn="$OPTARG" ;;
        A) age_crit="$OPTARG" ;;
        w) latence_warn="$OPTARG" ;;
        c) latence_crit="$OPTARG" ;;
        r) retard_warn="$OPTARG" ;;
        R) retard_crit="$OPTARG" ;;
        m) marge="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_warn age_crit latence_warn latence_crit retard_warn retard_crit marge; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Nagios"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
}

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

if [[ -z "$statut" ]]; then
    for statut in /usr/local/nagios/var/status.dat /var/cache/nagios4/status.dat /var/cache/nagios/status.dat /var/log/nagios/status.dat /var/spool/nagios/status.dat /opt/nagios/var/status.dat /var/cache/naemon/status.dat /var/lib/naemon/status.dat; do
        [[ -e "$statut" ]] && break
    done
fi
[[ -e "$statut" ]] || { echo "UNKNOWN - ${prefixe} : fichier status.dat introuvable (chemin par -f)"; exit $UNKNOWN; }
[[ -r "$statut" ]] || { echo "UNKNOWN - ${prefixe} : ${statut} illisible par $(id -un)"; exit $UNKNOWN; }
maintenant=$(date +%s)
IFS="$SEP" read -r cree version pid notifications controles hotes services latence retard enpanne < <(LC_ALL=C awk -v s="$SEP" -v t="$maintenant" -v marge="$marge" '
    / \{$/ { bloc = $1; actif = 0; prochain = 0; vu = 0; attente = 0; etat = 0; next }
    /^[ \t]*\}/ {
        if (bloc == "servicestatus") { n++; if (actif && vu) { l += attente; k++ } if (actif && prochain > 0 && t - prochain > marge) r++; if (etat != 0) p++ }
        if (bloc == "hoststatus") h++
        bloc = ""; next }
    { sub(/^[ \t]+/, ""); i = index($0, "="); cle = substr($0, 1, i - 1); v = substr($0, i + 1) }
    bloc == "info" && cle == "created" { c = v }
    bloc == "info" && cle == "version" { ver = v }
    bloc == "programstatus" && cle == "nagios_pid" { pid = v }
    bloc == "programstatus" && cle == "naemon_pid" { pid = v }
    bloc == "programstatus" && cle == "enable_notifications" { no = v }
    bloc == "programstatus" && (cle == "active_service_checks_enabled" || cle == "enable_service_checks") { ac = v }
    bloc == "servicestatus" && cle == "active_checks_enabled" { actif = v }
    bloc == "servicestatus" && cle == "has_been_checked" { vu = v }
    bloc == "servicestatus" && cle == "next_check" { prochain = v }
    bloc == "servicestatus" && cle == "check_latency" { attente = v }
    bloc == "servicestatus" && cle == "current_state" { etat = v }
    END { printf "%d%s%s%s%s%s%s%s%s%s%d%s%d%s%.2f%s%d%s%d\n", c, s, ver, s, pid, s, no, s, ac, s, h, s, n, s, (k ? l / k : 0), s, r, s, p }' "$statut")
(( cree > 0 )) || { echo "UNKNOWN - ${prefixe} : ${statut} n'est pas un fichier d'état Nagios"; exit $UNKNOWN; }
age=$((maintenant - cree))
comparer "$age" "$age_warn" "$age_crit" "fichier d'état figé depuis $(duree "$age")"
mesure age_statut "$age" s "$age_warn" "$age_crit"
# Naemon n'écrit pas toujours son PID dans le fichier d'état
[[ -n "$pid" && "$pid" != "0" && ! -d "/proc/${pid}" ]] && signaler $CRITICAL "processus ${pid} disparu"
[[ "$notifications" == "0" ]] && signaler $WARNING "notifications coupées pour tout le serveur"
[[ "$controles" == "0" ]] && signaler $WARNING "contrôles actifs coupés pour tout le serveur"
comparer "$latence" "$latence_warn" "$latence_crit" "latence moyenne de ${latence} s"
mesure latence "$latence" s "$latence_warn" "$latence_crit"
part=$(pourcent "$retard" "$services")
comparer "$part" "$retard_warn" "$retard_crit" "${retard} service(s) en retard sur ${services}, soit ${part} %"
mesure services_en_retard "$part" % "$retard_warn" "$retard_crit"
mesure services "$services"
mesure hotes "$hotes"
mesure services_en_anomalie "$enpanne"
conclure "version ${version}, ${hotes} hôte(s), ${services} service(s), latence moyenne de ${latence} s, état écrit il y a ${age} s"
