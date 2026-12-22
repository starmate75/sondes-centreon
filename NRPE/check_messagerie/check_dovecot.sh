#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dovecot.sh
# Description : Supervise un serveur IMAP Dovecot : services proches de leur
#               limite de processus, connexions refusées et utilisateurs
#               connectés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_dovecot.sh [-S] [-w <n>] [-c <n>] [-f <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Chaque téléphone garde plusieurs connexions IMAP ouvertes. À la limite de
# processus de imap ou de imap-login, Dovecot fait patienter puis refuse les
# suivantes, avec un seul avertissement dans son journal. Les services limités
# à un processus par conception (anvil, auth, log…) ne sont pas jugés sur ce
# critère.
#
# Avec -S, autoriser les commandes : centreon-engine ALL=(root) NOPASSWD:
# /usr/bin/doveadm -f tab service status, /usr/bin/doveadm -f tab who
#
# Contrôles :
#   - Dovecot arrêté → CRITICAL ; accès refusé → UNKNOWN
#   - processus d'un service ≥ -w / -c % de sa limite (défaut 80 / 95)
#   - connexions refusées par un service depuis moins de -f minutes → CRITICAL
#   - service qui plante depuis moins de -f minutes → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_dovecot]=/usr/lib/nagios/plugins/check_dovecot.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

sudo=0
occupation_warning=80
occupation_critical=95
fenetre=60
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -S  Lancer doveadm par sudo
  -w  Processus d'un service avant WARNING, en % de process_limit (défaut 80)
  -c  Processus d'un service avant CRITICAL, en % de process_limit (défaut 95)
  -f  Ancienneté maximale d'un refus de connexion ou d'un plantage pour le
      signaler, en minutes (défaut 60)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "Sw:c:f:t:h" opt; do
    case $opt in
        S) sudo=1 ;;
        w) occupation_warning="$OPTARG" ;;
        c) occupation_critical="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in occupation_warning occupation_critical fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in doveadm timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Dovecot"
etat=$OK
problemes=()
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

commande=(timeout "$delai")
(( sudo == 1 )) && commande+=(sudo -n)
services=$("${commande[@]}" doveadm -f tab service status 2>&1)
if [[ "$services" != name* ]]; then
    case $services in
        *ermission*|*"assword is required"*) echo "UNKNOWN - ${prefixe} : accès refusé, essayer l'option -S"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : arrêté ou injoignable ($(tail -1 <<< "$services" | tr '|' '/' | cut -c1-140))"; exit $CRITICAL ;;
    esac
fi
maintenant=$(date +%s)
total=0; pire=0; nom_pire=""
while IFS="$SEP" read -r nom processus limite refus plantage; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    if (( limite > 1 )); then
        taux=$((processus * 100 / limite))
        (( taux > pire )) && { pire=$taux; nom_pire=$nom; }
        comparer "$taux" "$occupation_warning" "$occupation_critical" "service ${nom} : ${processus} processus sur ${limite} (${taux} %)"
    fi
    (( refus > 0 && maintenant - refus < ${fenetre%.*} * 60 )) && signaler $CRITICAL "service ${nom} : connexions refusées il y a $(duree $((maintenant - refus)))"
    (( plantage > 0 && maintenant - plantage < ${fenetre%.*} * 60 )) && signaler $WARNING "service ${nom} : plantage il y a $(duree $((maintenant - plantage)))"
# Colonnes repérées par leur titre : leur ordre change selon les versions
done < <(awk -F'\t' -v sep="$SEP" 'NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
    $1 != "" { print $1 sep $(col["process_count"]) + 0 sep $(col["process_limit"]) + 0 sep (col["last_drop_warning"] ? $(col["last_drop_warning"]) + 0 : 0) sep (col["exit_failure_last"] ? $(col["exit_failure_last"]) + 0 : 0) }' <<< "$services")
connectes=$("${commande[@]}" doveadm -f tab who 2>/dev/null | awk -F'\t' 'NR > 1 && $1 != "" { u[$1] = 1; c += $2 } END { n = 0; for (i in u) n++; print n, c + 0 }')
read -r utilisateurs connexions <<< "$connectes"
mesure services "$total"
mesure service_le_plus_charge "$pire" % "$occupation_warning" "$occupation_critical"
mesure utilisateurs "${utilisateurs:-0}"
mesure connexions "${connexions:-0}"
conclure "${utilisateurs:-0} utilisateur(s) et ${connexions:-0} connexion(s), service le plus chargé à ${pire} % de sa limite${nom_pire:+ (${nom_pire})}"
