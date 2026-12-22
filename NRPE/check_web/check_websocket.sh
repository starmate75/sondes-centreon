#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_websocket.sh
# Description : Ouvre une vraie connexion WebSocket : négociation, preuve de
#               protocole et aller-retour ping-pong
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_websocket.sh <ip> [-p <n>] [-S] [-b <valeur>]
#               [-n <valeur>] [-o <valeur>] [-P <valeur>] [-w <n>] [-c <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Derrière un mandataire mal réglé, les pages s'affichent et le WebSocket
# échoue : en-têtes Upgrade perdus, réponse 200 ou 400 à la place de 101. La
# sonde vérifie la clé Sec-WebSocket-Accept, puis envoie un ping et attend le
# pong : l'application est bien au bout du tuyau.
#
# Contrôles :
#   - injoignable, ou réponse autre que 101 → CRITICAL ; 401 ou 403 → UNKNOWN
#   - clé Sec-WebSocket-Accept fausse → CRITICAL
#   - aucun pong → CRITICAL
#   - échange complet ≥ -w / -c ms (défaut 1000 / 5000)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/websocket_credentials.conf ;
# facultatif) :
# Jeton Bearer, si le service l'exige :
#   WS_JETON="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_websocket.sh 192.0.2.10
#
#   Service chiffré derrière un mandataire :
#   ./check_websocket.sh 192.0.2.10 -S -p 443 -n appli.exemple.fr -b /ws
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_websocket.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=80
tls=0
chemin="/"
nom_hote=""
origine=""
sous_protocole=""
temps_warning=1000
temps_critical=5000
fichier_creds="/etc/centreon/websocket_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur WebSocket (premier argument)
  -p  Port (défaut 80)
  -S  Connexion chiffrée (wss)
  -b  Chemin du service (défaut /)
  -n  Nom d'hôte à présenter (en-tête Host et SNI ; l'adresse par défaut)
  -o  En-tête Origin, si le serveur filtre les origines
  -P  Sous-protocole demandé (exemple : graphql-ws)
  -w  Temps de l'échange complet avant WARNING, en ms (défaut 1000)
  -c  Temps de l'échange complet avant CRITICAL, en ms (défaut 5000)
  -C  Fichier d'identifiants (défaut /etc/centreon/websocket_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sb:n:o:P:w:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) tls=1 ;;
        b) chemin="$OPTARG" ;;
        n) nom_hote="$OPTARG" ;;
        o) origine="$OPTARG" ;;
        P) sous_protocole="$OPTARG" ;;
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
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
for outil in openssl timeout od; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

prefixe="WebSocket ${hote}"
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

[[ -z "$nom_hote" ]] && nom_hote=$hote
cle=$(openssl rand -base64 16)
attendue=$(printf '%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11' "$cle" | openssl dgst -sha1 -binary | openssl base64)
port_affiche=":${port}"
[[ "$port" == "80" || "$port" == "443" ]] && port_affiche=""
demande="GET ${chemin} HTTP/1.1"$'\r\n'"Host: ${nom_hote}${port_affiche}"$'\r\n'"Upgrade: websocket"$'\r\n'"Connection: Upgrade"$'\r\n'"Sec-WebSocket-Key: ${cle}"$'\r\n'"Sec-WebSocket-Version: 13"$'\r\n'
[[ -n "$origine" ]] && demande+="Origin: ${origine}"$'\r\n'
[[ -n "$sous_protocole" ]] && demande+="Sec-WebSocket-Protocol: ${sous_protocole}"$'\r\n'
[[ -n "${WS_JETON:-}" ]] && demande+="Authorization: Bearer ${WS_JETON}"$'\r\n'

debut=$(date +%s%N)
if (( tls == 1 )); then
    sni=()
    [[ "$nom_hote" =~ ^[0-9.]+$|: ]] || sni=(-servername "$nom_hote")
    coproc tunnel { timeout "$delai" openssl s_client -quiet -connect "${hote}:${port}" "${sni[@]}" 2>/dev/null; }
    exec 3<&"${tunnel[0]}" 4>&"${tunnel[1]}"
else
    timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$hote" "$port" 2>/dev/null || { echo "CRITICAL - ${prefixe} : port ${port} injoignable"; exit $CRITICAL; }
    exec 3<>"/dev/tcp/${hote}/${port}" 4>&3
fi
printf '%s\r\n' "$demande" >&4 2>/dev/null
code=""; recue=""
while IFS= read -r -t "$delai" ligne <&3; do
    ligne=${ligne%$'\r'}
    [[ -z "$ligne" ]] && break
    [[ -z "$code" ]] && { code=$(awk '{ print $2 }' <<< "$ligne"); premiere=$ligne; }
    [[ "${ligne,,}" == sec-websocket-accept:* ]] && recue=$(tr -d ' ' <<< "${ligne#*:}")
done
case $code in
    101) ;;
    401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code} sur ${chemin})"; exit $UNKNOWN ;;
    "") echo "CRITICAL - ${prefixe} : aucune réponse HTTP sur le port ${port}"; exit $CRITICAL ;;
    *) echo "CRITICAL - ${prefixe} : passage en WebSocket refusé sur ${chemin} (${premiere:0:80})"; exit $CRITICAL ;;
esac
[[ "$recue" == "$attendue" ]] || { echo "CRITICAL - ${prefixe} : clé Sec-WebSocket-Accept fausse, un intermédiaire répond à la place du service"; exit $CRITICAL; }
# Ping masqué (masque nul) de charge « centreon », puis lecture jusqu'au pong 0x8A
printf '\x89\x88\x00\x00\x00\x00centreon' >&4
recu=$(timeout "$delai" bash -c 'r=""; while IFS= read -r -n1 -d "" c; do r+=$c; [[ "$r" == *centreon ]] && { printf oui; exit 0; }; done' <&3)
[[ "$recu" == "oui" ]] || { echo "CRITICAL - ${prefixe} : connexion établie, mais aucun pong en ${delai} s"; exit $CRITICAL; }
temps=$(( ($(date +%s%N) - debut) / 1000000 ))
# Fermeture propre, code 1000
printf '\x88\x82\x00\x00\x00\x00\x03\xe8' >&4 2>/dev/null
comparer "$temps" "$temps_warning" "$temps_critical" "échange en ${temps} ms"
mesure temps_echange "$temps" ms "$temps_warning" "$temps_critical"
conclure "connexion établie sur ${chemin}, ping-pong en ${temps} ms"
