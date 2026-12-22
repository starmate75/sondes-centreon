#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_maj_securite_auto.sh
# Description : Vérifie que les mises à jour de sécurité automatiques
#               (unattended-upgrades, dnf-automatic) sont actives, passent
#               vraiment et n'échouent pas
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_maj_securite_auto.sh [-H <n>] [-T] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Activer les mises à jour automatiques et les croire en place sont deux choses
# : une question de configuration posée par un paquet, une minuterie masquée,
# et plus rien n'est installé. Sur RHEL, dnf-automatic se contente par défaut
# de télécharger.
#
# Droits : root, donc sudo dans la commande NRPE ; le journal des mises à jour
# lui est réservé
#
# Contrôles :
#   - service absent, désactivé ou minuterie arrêtée → CRITICAL
#   - dernier passage plus vieux que -H heures (défaut 48) → CRITICAL
#   - dernier passage en erreur → CRITICAL ; paquets laissés de côté → WARNING
#   - téléchargement sans installation → WARNING, sauf avec -T
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Machine allumée la semaine seulement :
#   ./check_maj_securite_auto.sh -H 80
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_maj_securite_auto]=/usr/bin/sudo /usr/lib/nagios/plugins/check_maj_securite_auto.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

age=48
telechargement_ok=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -H  Âge maximum du dernier passage, en heures (défaut 48)
  -T  Accepter un téléchargement sans installation (dnf-automatic)
AIDE
}

while getopts "H:Th" opt; do
    case $opt in
        H) age="$OPTARG" ;;
        T) telechargement_ok=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$age" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour age : ${age}"; exit $UNKNOWN; }
command -v systemctl >/dev/null 2>&1 || { echo "UNKNOWN - systemctl introuvable"; exit $UNKNOWN; }

prefixe="Mises à jour automatiques"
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
maintenant=$(date +%s); dernier=0; retenus=""
if command -v unattended-upgrade >/dev/null 2>&1; then
    outil="unattended-upgrades"; journal=/var/log/unattended-upgrades/unattended-upgrades.log
    [[ "$(apt-config dump 2>/dev/null | sed -nE 's/^APT::Periodic::Unattended-Upgrade "([^"]*)".*/\1/p')" =~ ^(0|)$ ]] && signaler $CRITICAL "installé mais désactivé (APT::Periodic::Unattended-Upgrade)"
    minuterie=apt-daily-upgrade.timer
    if [[ -s "$journal" || -s "${journal}.1" ]]; then
        # Dernier passage : tout ce qui suit la dernière ligne « Starting unattended upgrades script »
        passage=$(cat "${journal}.1" "$journal" 2>/dev/null | awk '/Starting unattended upgrades script/ { t = "" } { t = t $0 "\n" } END { printf "%s", t }')
        dernier=$(date -d "$(head -1 <<< "$passage" | cut -c1-19)" +%s 2>/dev/null)
        # Les listes de miroirs (auxfiles) sont prises à tort pour des paquets : erreur sans effet
        erreur=$(grep -E '^[-0-9]+ [0-9:,]+ ERROR|Traceback' <<< "$passage" | grep -vF /auxfiles/ | head -1 | cut -c25-180)
        [[ -n "$erreur" ]] && signaler $CRITICAL "dernier passage en erreur : ${erreur}"
        retenus=$(grep -iE 'packages? .*kept back|has conffile prompt|blacklisted' <<< "$passage" | head -1 | cut -c25-180)
        [[ -n "$retenus" ]] && signaler $WARNING "paquets laissés de côté : ${retenus}"
    fi
elif rpm -q dnf-automatic >/dev/null 2>&1; then
    outil="dnf-automatic"; minuterie=""
    for t in dnf-automatic.timer dnf-automatic-install.timer dnf-automatic-download.timer dnf-automatic-notifyonly.timer; do systemctl is-active --quiet "$t" && { minuterie=$t; break; }; done
    minuterie=${minuterie:-dnf-automatic.timer}
    applique=$(sed -nE 's/^ *apply_updates *= *([^ ]+).*/\1/p' /etc/dnf/automatic.conf 2>/dev/null | tail -1)
    [[ "$minuterie" == "dnf-automatic-install.timer" ]] && applique=yes
    [[ "$minuterie" =~ (download|notifyonly) ]] && applique=no
    [[ ! "${applique,,}" =~ ^(yes|true|1)$ && "$telechargement_ok" == "0" ]] && signaler $WARNING "les mises à jour sont téléchargées mais pas installées (apply_updates)"
    service=${minuterie%.timer}.service
    quand=$(systemctl show "$service" -p ExecMainExitTimestamp --value 2>/dev/null)
    [[ -n "$quand" ]] && dernier=$(date -d "$quand" +%s 2>/dev/null)
    resultat=$(systemctl show "$service" -p Result --value 2>/dev/null)
    [[ -n "$quand" && "$resultat" != "success" ]] && signaler $CRITICAL "dernier passage en échec (${resultat})"
else
    signaler $CRITICAL "ni unattended-upgrades ni dnf-automatic installé"; conclure ""
fi
systemctl is-active --quiet "$minuterie" || signaler $CRITICAL "minuterie ${minuterie} arrêtée"
# La minuterie garde la date de son dernier déclenchement à travers les redémarrages
if (( ${dernier:-0} == 0 )); then
    quand=$(systemctl show "$minuterie" -p LastTriggerUSec --value 2>/dev/null); [[ -n "$quand" && "$quand" != "n/a" ]] && dernier=$(date -d "$quand" +%s 2>/dev/null)
fi
if (( ${dernier:-0} == 0 )); then
    allume=$(( $(cut -d. -f1 /proc/uptime) / 3600 )); age_h=0
    LC_ALL=C awk -v u="$allume" -v a="$age" 'BEGIN { exit !(u >= a) }' && signaler $CRITICAL "aucun passage depuis le démarrage, il y a ${allume} h"
    passe="aucun passage encore"
else
    age_h=$(( (maintenant - dernier) / 3600 )); passe="dernier passage il y a ${age_h} h"
    comparer "$age_h" "" "$age" "$passe"
fi
mesure age_dernier_passage "$age_h" "h" "" "$age"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${outil} actif, ${passe}"
