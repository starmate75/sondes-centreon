#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_openvpn.sh
# Description : Supervise OpenVPN sur le serveur ou le client : instance
#               arrêtée, fichier d'état figé, certificats et liste de
#               révocation proches de l'expiration
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_openvpn.sh [-s <valeur>] [-a <n>] [-m <n>] [-M <n>]
#               [-w <n>] [-c <n>] [-u <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La liste de révocation (CRL) d'easy-rsa expire au bout de six mois. Ce
# jour-là, OpenVPN refuse tous les clients, d'un coup, avec des certificats
# pourtant valables : c'est la panne la plus déroutante de ce logiciel, et la
# plus facile à prévoir.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - instance systemd openvpn activée et arrêtée → CRITICAL
#   - fichier d'état plus vieux que -a secondes (défaut 300) → CRITICAL
#   - CRL ou certificat cité dans les configurations, expirant sous -w / -c
#     jours (défaut 30 / 7)
#   - client exigé par -u absent → CRITICAL ; clients connectés < -m →
#     CRITICAL, ≥ -M → WARNING
#   - ni configuration ni fichier d'état → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Trois agences toujours connectées :
#   ./check_openvpn.sh -u agence-nord,agence-sud,agence-est
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_openvpn]=/usr/bin/sudo /usr/lib/nagios/plugins/check_openvpn.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

etats=""
age=300
minimum=""
maximum=""
jours_warning=30
jours_critical=7
clients=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -s  Fichiers d'état, séparés par des virgules (défaut : ceux de /run et de
      /var/log/openvpn)
  -a  Âge du fichier d'état avant CRITICAL, en secondes (défaut 300)
  -m  Nombre minimal de clients connectés (facultatif)
  -M  Nombre de clients connectés avant WARNING (facultatif)
  -w  Jours avant expiration d'un certificat pour WARNING (défaut 30)
  -c  Jours avant expiration d'un certificat pour CRITICAL (défaut 7)
  -u  Clients exigés (presents de certificat), séparés par des virgules
AIDE
}

while getopts "s:a:m:M:w:c:u:h" opt; do
    case $opt in
        s) etats="$OPTARG" ;;
        a) age="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        M) maximum="$OPTARG" ;;
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        u) clients="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age minimum maximum jours_warning jours_critical; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }

prefixe="OpenVPN"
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
total=0; connectes=0; presents=","; jours_min=""; premier=""
while read -r unite; do
    [[ -z "$unite" ]] && continue
    total=$((total + 1)); [[ "$(systemctl is-active "$unite" 2>/dev/null)" == "active" ]] || signaler $CRITICAL "${unite%.service} activé au démarrage mais arrêté"
done < <(find /etc/systemd/system -name 'openvpn*@*.service' -path '*.wants/*' -printf '%f\n' 2>/dev/null | sort -u)
liste=${etats//,/ }
[[ -z "$liste" ]] && liste=$(find /run/openvpn /run/openvpn-server /run/openvpn-client /var/log/openvpn -maxdepth 1 -type f \( -name '*status*' -o -path '/run/*.log' \) 2>/dev/null | sort)
for f in $liste; do
    [[ -r "$f" ]] || { signaler $CRITICAL "${f} absent"; continue; }
    ecart=$(( $(date +%s) - $(stat -c %Y "$f") )); (( ecart > ${age%.*} )) && { signaler $CRITICAL "${f##*/} figé depuis $(duree "$ecart")"; continue; }
    # Trois formats possibles, selon « status-version »
    vus=$(awk '/^CLIENT_LIST[,\t]/ { split($0, a, /[,\t]/); print a[2]; next } /^Common Name,/ { p = 1; next } /^ROUTING TABLE/ { p = 0 } p { split($0, a, ","); print a[1] }' "$f")
    n=$(grep -c . <<< "$vus"); connectes=$((connectes + n)); presents+="$(paste -sd',' <<< "$vus"),"
done
for u in ${clients//,/ }; do [[ "$presents" == *",${u},"* ]] || signaler $CRITICAL "client ${u} non connecté"; done
[[ -n "$minimum" ]] && (( connectes < ${minimum%.*} )) && signaler $CRITICAL "${connectes} client(s) connecté(s) pour ${minimum} attendu(s)"
comparer "$connectes" "$maximum" "" "${connectes} client(s) connecté(s)"
# Expiration d'un fichier : $1 = chemin, $2 = crl ou x509, $3 = libellé
expiration() {
    local fin jours
    if [[ ! -r "$1" ]]; then signaler $CRITICAL "$3 $1 absent"; return; fi
    if [[ "$2" == "crl" ]]; then fin=$(openssl crl -in "$1" -noout -nextupdate 2>/dev/null); else fin=$(openssl x509 -in "$1" -noout -enddate 2>/dev/null); fi
    fin=$(date -d "${fin#*=}" +%s 2>/dev/null); [[ -n "$fin" ]] || { signaler $UNKNOWN "$3 $1 illisible"; return; }
    jours=$(( (fin - $(date +%s)) / 86400 )); (( fin < $(date +%s) )) && jours=-1
    controles=$((controles + 1)); [[ -z "$jours_min" || $jours -lt $jours_min ]] && { jours_min=$jours; premier="$3 ${1##*/}"; }
    if (( jours < 0 )); then signaler $CRITICAL "$3 ${1##*/} expiré$( [[ "$2" == "crl" ]] && echo ", tous les clients sont refusés")"
    elif (( jours < ${jours_critical%.*} )); then signaler $CRITICAL "$3 ${1##*/} expire dans ${jours} j (seuil ${jours_critical})"
    elif (( jours < ${jours_warning%.*} )); then signaler $WARNING "$3 ${1##*/} expire dans ${jours} j (seuil ${jours_warning})"; fi
}
controles=0; fichiers_conf=0
for f in /etc/openvpn/*.conf /etc/openvpn/server/*.conf /etc/openvpn/client/*.conf; do
    [[ -r "$f" ]] || continue
    fichiers_conf=$((fichiers_conf + 1))
    while read -r mot chemin _; do
        chemin=${chemin//\"/}; [[ "$chemin" == /* ]] || chemin="$(dirname "$f")/${chemin}"
        case $mot in crl-verify) expiration "$chemin" crl "liste de révocation" ;; cert) expiration "$chemin" x509 "certificat" ;; ca) expiration "$chemin" x509 "autorité" ;; esac
    done < <(grep -E '^\s*(crl-verify|cert|ca)\s' "$f")
done
[[ $total -gt 0 || $fichiers_conf -gt 0 || -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : ni configuration ni fichier d'état sur cette machine"; exit $UNKNOWN; }
mesure clients "$connectes" "" "$maximum"
[[ -n "$jours_min" ]] && mesure jours_restants "$jours_min" "" "${jours_warning}:" "${jours_critical}:"
conclure "${connectes} client(s) connecté(s), ${controles} certificat(s) et liste(s) contrôlés${jours_min:+, le premier à expirer dans ${jours_min} j (${premier})}"
