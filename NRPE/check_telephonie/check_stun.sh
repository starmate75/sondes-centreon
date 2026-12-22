#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_stun.sh
# Description : Vérifie un serveur STUN ou TURN (coturn, Jitsi, visioconférence
#               WebRTC) par une vraie demande d'adresse en UDP
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_stun.sh <ip> [-p <n>] [-a <valeur>] [-w <n>] [-c <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans serveur STUN, une visioconférence s'ouvre normalement et reste sans son
# ni image pour ceux qui sont derrière une box. Comme tout se passe en UDP, un
# simple test de port ne prouve rien : la sonde attend une vraie réponse, et
# vérifie son identifiant de transaction.
#
# Contrôles :
#   - aucune réponse après trois essais, ou réponse d'erreur → CRITICAL
#   - adresse renvoyée différente de -a (facultatif) → WARNING
#   - temps de réponse ≥ -w / -c ms (défaut 500 / 2000)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_stun.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_stun.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=3478
adresse_attendue=""
temps_warning=500
temps_critical=2000
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur STUN (premier argument)
  -p  Port (défaut 3478)
  -a  Adresse publique que le serveur doit renvoyer au poller
  -w  Temps de réponse avant WARNING, en ms (défaut 500)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 2000)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:a:w:c:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        a) adresse_attendue="$OPTARG" ;;
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port temps_warning temps_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in timeout od; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="STUN ${hote}"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

# Demande « Binding » : type 0x0001, longueur nulle, cookie fixe, puis 12 octets de transaction
transaction=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
demande='\x00\x01\x00\x00\x21\x12\xa4\x42'$(sed 's/../\\x&/g' <<< "$transaction")
exec 3<>"/dev/udp/${hote}/${port}" || { echo "UNKNOWN - ${prefixe} : adresse introuvable"; exit $UNKNOWN; }
attente=$(( ${delai%.*} / 3 )); (( attente < 1 )) && attente=1
essai=0; recu=""
while (( essai < 3 )) && [[ -z "$recu" ]]; do
    essai=$((essai + 1))
    debut=$(date +%s%N)
    printf '%b' "$demande" >&3 2>/dev/null
    recu=$(timeout "$attente" dd bs=1500 count=1 <&3 2>/dev/null | od -An -v -tx1 | tr -d ' \n')
    temps=$(( ($(date +%s%N) - debut) / 1000000 ))
done
[[ -z "$recu" ]] && { echo "CRITICAL - ${prefixe} : aucune réponse en UDP sur le port ${port} après ${essai} essais"; exit $CRITICAL; }
[[ "${recu:8:32}" == "2112a442${transaction}" ]] || { echo "CRITICAL - ${prefixe} : la réponse n'est pas celle d'un serveur STUN"; exit $CRITICAL; }
[[ "${recu:0:4}" == "0101" ]] || { echo "CRITICAL - ${prefixe} : demande refusée par le serveur (type 0x${recu:0:4})"; exit $CRITICAL; }
# Attributs : type (2 octets), longueur (2), valeur alignée sur 4 octets
position=40; adresse=""
while (( position < ${#recu} )); do
    genre=${recu:position:4}; longueur=$((16#${recu:position+4:4})); valeur=${recu:position+8:longueur*2}
    # 0x0020 : adresse masquée par le cookie ; famille 01 = IPv4
    if [[ "$genre" == "0020" && "${valeur:2:2}" == "01" ]]; then
        masquee=$(( 16#${valeur:8:8} ^ 16#2112a442 ))
        adresse="$((masquee >> 24 & 255)).$((masquee >> 16 & 255)).$((masquee >> 8 & 255)).$((masquee & 255))"
    fi
    position=$((position + 8 + (longueur + 3) / 4 * 8))
done
[[ -n "$adresse_attendue" && "$adresse" != "$adresse_attendue" ]] && signaler $WARNING "adresse renvoyée ${adresse:-absente}, ${adresse_attendue} attendue"
(( essai > 1 )) && signaler $WARNING "réponse au bout de ${essai} essais, paquets perdus"
comparer "$temps" "$temps_warning" "$temps_critical" "réponse en ${temps} ms"
mesure temps_reponse "$temps" ms "$temps_warning" "$temps_critical"
conclure "poller vu en ${adresse:-IPv6}, réponse en ${temps} ms"
