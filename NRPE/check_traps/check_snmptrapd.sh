#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_snmptrapd.sh
# Description : Contrôle la réception des traps SNMP sur un poller : démons,
#               port d'écoute, file en attente et paquets perdus
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_snmptrapd.sh [-p <n>] [-d <valeur>] [-f <valeur>]
#               [-w <n>] [-c <n>] [-a <n>] [-r <valeur>] [-m <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Les traps n'ont pas d'accusé de réception. Si snmptrapd tourne mais que rien
# ne vide sa file, ou si le tampon du noyau déborde pendant une rafale, les
# alertes des équipements disparaissent sans aucune trace.
#
# Droits : root, donc sudo dans la commande NRPE ; snmptrapd.conf n'est lisible
# que de root
#
# Contrôles :
#   - Démon absent → CRITICAL
#   - Port UDP sans écoute → CRITICAL
#   - Traps en attente, en nombre et en âge : le traitement est arrêté ou
#     débordé
#   - Paquets jetés par le noyau, tampon plein → WARNING pendant -m minutes
#   - Réglages sans traphandle → CRITICAL : les traps reçus ne vont nulle part
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Poller avec SNMPTT :
#   ./check_snmptrapd.sh -d snmptrapd,snmptt -f /var/spool/snmptt
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_snmptrapd]=/usr/bin/sudo /usr/lib/nagios/plugins/check_snmptrapd.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

port=162
demons="snmptrapd,centreontrapd"
file="/var/spool/centreontrapd"
attente_warn=50
attente_crit=500
age_max=300
reglages="/etc/snmp/snmptrapd.conf"
fenetre=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Port d'écoute (défaut 162)
  -d  Démons attendus, séparés par des virgules (défaut
      snmptrapd,centreontrapd)
  -f  Répertoire de la file en attente (défaut /var/spool/centreontrapd ;
      /var/spool/snmptt pour SNMPTT)
  -w  Traps en attente, WARNING (défaut 50)
  -c  Traps en attente, CRITICAL (défaut 500)
  -a  Âge du plus ancien trap en attente en secondes, CRITICAL (défaut 300)
  -r  Réglages de snmptrapd (défaut /etc/snmp/snmptrapd.conf)
  -m  Durée en minutes pendant laquelle une perte reste signalée (défaut 60)
AIDE
}

while getopts "p:d:f:w:c:a:r:m:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) demons="$OPTARG" ;;
        f) file="$OPTARG" ;;
        w) attente_warn="$OPTARG" ;;
        c) attente_crit="$OPTARG" ;;
        a) age_max="$OPTARG" ;;
        r) reglages="$OPTARG" ;;
        m) fenetre="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in port attente_warn attente_crit age_max fenetre; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in ss pgrep; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Réception des traps"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_snmptrapd_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
}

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
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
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
for demon in ${demons//,/ }; do
    # Un démon Perl porte le nom de son interpréteur ou le sien : la ligne de commande départage
    pgrep -x "$demon" >/dev/null 2>&1 || pgrep -f "(^|/)${demon}( |$)" >/dev/null 2>&1 || signaler $CRITICAL "${demon} arrêté"
done
ecoute=$(ss -Hunl "sport = :${port}" 2>/dev/null)
[[ -z "$ecoute" ]] && signaler $CRITICAL "personne n'écoute le port UDP ${port}"
if [[ -r "$reglages" ]]; then
    grep -qE '^[[:space:]]*traphandle[[:space:]]' "$reglages" || signaler $CRITICAL "aucun traphandle dans ${reglages} : les traps reçus sont perdus"
elif [[ -e "$reglages" ]]; then signaler $UNKNOWN "${reglages} illisible par $(id -un)"
else signaler $CRITICAL "${reglages} absent"; fi

attente=0; age=0
if [[ -d "$file" && -r "$file" && -x "$file" ]]; then
    IFS="$SEP" read -r attente plus_vieux < <(find "$file" -type f -name '#*' -printf '%T@\n' 2>/dev/null | sort -n | awk -v s="$SEP" 'NR == 1 { v = $1 } END { print NR s int(v) }')
    (( attente > 0 )) && age=$(( $(date +%s) - plus_vieux ))
    comparer "$attente" "$attente_warn" "$attente_crit" "${attente} traps en attente"
    (( attente > 0 )) && comparer "$age" "" "$age_max" "plus ancien trap en attente depuis $(duree "$age")"
elif [[ -d "$file" ]]; then signaler $UNKNOWN "${file} illisible par $(id -un)"
else signaler $UNKNOWN "file ${file} absente (chemin par -f)"; fi
mesure en_attente "$attente" "" "$attente_warn" "$attente_crit"
mesure age_file "$age" s "" "$age_max"

# Dernière colonne de /proc/net/udp : paquets jetés par le noyau pour cette prise
printf -v port_hexa '%04X' "$port"
jetes=$(cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v p=":${port_hexa}$" '$2 ~ p { t += $NF } END { print t + 0 }')
hausse_de jetes "$jetes"
(( hausse > 0 )) && signaler $WARNING "${hausse} trap(s) jeté(s) par le noyau, tampon de réception plein"
enregistrer
mesure traps_jetes "$jetes" c
conclure "${demons//,/ et } en marche, port ${port} à l'écoute, ${attente} trap(s) en attente"
