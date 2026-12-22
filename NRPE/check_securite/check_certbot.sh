#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_certbot.sh
# Description : Vérifie le renouvellement automatique des certificats Let's
#               Encrypt : minuterie, dernier passage et certificats que certbot
#               ne renouvelle plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_certbot.sh [-R <valeur>] [-w <n>] [-c <n>] [-H <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un certificat de 90 jours se renouvelle à 30 jours de la fin. À 25, c'est
# donc déjà en panne, et il reste trois semaines pour réparer au lieu d'une
# nuit. Le dossier renewal garde aussi des domaines abandonnés, qui font
# échouer chaque passage.
#
# Contrôle fait côté serveur : le certificat réellement servi se vérifie avec
# check_certificat.sh.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - certificat expirant dans moins de -w / -c jours (défaut 25 / 10)
#   - aucune minuterie ni tâche cron pour certbot → CRITICAL
#   - dernier passage plus vieux que -H heures (défaut 36) ou en échec →
#     WARNING
#   - certificat présent mais sans configuration de renouvellement → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Certificats de courte durée :
#   ./check_certbot.sh -w 4 -c 2
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_certbot]=/usr/bin/sudo /usr/lib/nagios/plugins/check_certbot.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

racine="/etc/letsencrypt"
seuil_warning=25
seuil_critical=10
age=36

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -R  Répertoire de certbot (défaut /etc/letsencrypt)
  -w  Expiration avant WARNING, en jours (défaut 25 : certbot aurait dû
      renouveler à 30)
  -c  Expiration avant CRITICAL, en jours (défaut 10)
  -H  Âge maximum du dernier passage, en heures (défaut 36)
AIDE
}

while getopts "R:w:c:H:h" opt; do
    case $opt in
        R) racine="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        H) age="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical age; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }

prefixe="Certbot"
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

exiger_root
[[ -d "${racine}/live" ]] || { echo "UNKNOWN - ${prefixe} : aucun certificat dans ${racine}/live"; exit $UNKNOWN; }
total=0; plus_proche=""
for d in "${racine}"/live/*/; do
    f="${d}cert.pem"; [[ -e "$f" ]] || continue
    nom=$(basename "$d"); total=$((total + 1))
    fin=$(openssl x509 -noout -enddate -in "$f" 2>/dev/null | cut -d= -f2); [[ -n "$fin" ]] || { signaler $CRITICAL "${nom} : certificat illisible"; continue; }
    reste=$(( ($(date -d "$fin" +%s) - $(date +%s)) / 86400 ))
    [[ -z "$plus_proche" ]] || (( reste < plus_proche )) && plus_proche=$reste
    if (( reste < ${seuil_critical%.*} )); then signaler $CRITICAL "${nom} expire dans ${reste} j"
    elif (( reste < ${seuil_warning%.*} )); then signaler $WARNING "${nom} expire dans ${reste} j, renouvellement en panne"; fi
    [[ -f "${racine}/renewal/${nom}.conf" ]] || signaler $WARNING "${nom} : aucune configuration de renouvellement"
done
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun certificat dans ${racine}/live"; exit $UNKNOWN; }
planifie=""
for t in certbot.timer certbot-renew.timer snap.certbot.renew.timer; do systemctl is-active --quiet "$t" 2>/dev/null && planifie=$t; done
[[ -z "$planifie" ]] && planifie=$(grep -rlsE '^[^#]*certbot.*renew' /etc/crontab /etc/cron.d /etc/cron.daily /etc/cron.weekly /var/spool/cron 2>/dev/null | head -n 1)
# Le fichier cron de Debian se tait dès que systemd est présent
[[ "$planifie" == "/etc/cron.d/certbot" && -d /run/systemd/system ]] && planifie=""
[[ -n "$planifie" ]] || signaler $CRITICAL "aucun renouvellement planifié (certbot.timer arrêté)"
journal=$(ls -t /var/log/letsencrypt/letsencrypt.log* 2>/dev/null | head -n 1); age_h=0
if [[ -n "$journal" ]]; then
    age_h=$(( ($(date +%s) - $(stat -c %Y "$journal")) / 3600 )); comparer "$age_h" "$age" "" "dernier passage de certbot il y a $(duree $((age_h * 3600)))"
    echec=$(grep -E 'Failed to renew certificate|renew failure\(s\)' "$journal" | head -n 1 | sed -E 's/^.*Failed to renew certificate ([^ ]+) with error: /\1 : /' | cut -c1-140)
    [[ -n "$echec" ]] && signaler $WARNING "dernier renouvellement en échec : ${echec}"
fi
mesure certificats "$total"
mesure jours_restants "${plus_proche:-0}" "" "${seuil_warning}:" "${seuil_critical}:"
mesure age_dernier_passage "$age_h" "h" "$age"
conclure "${total} certificat(s), première expiration dans ${plus_proche} j, renouvellement planifié (${planifie##*/})"
