#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_radius.sh
# Description : Vérifie qu'un serveur RADIUS authentifie vraiment : test de
#               vie, connexion d'un compte de test et protection contre la
#               faille BlastRADIUS
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_radius.sh <ip> [-p <n>] [-w <n>] [-c <n>] [-M]
#               [-a <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le serveur RADIUS tourne, mais son annuaire ne répond plus : plus personne
# n'entre sur le Wi-Fi ni sur le VPN. Seule une vraie authentification le
# montre. Un secret partagé erroné, lui, ne donne aucune réponse du tout, comme
# un serveur éteint.
#
# Contrôles :
#   - aucune réponse → CRITICAL : serveur arrêté, secret erroné, ou poller non
#     déclaré comme client
#   - compte de test refusé → CRITICAL
#   - temps de réponse ≥ -w / -c ms (défaut 1000 / 3000)
#   - avec -a, attribut absent de la réponse → CRITICAL ; avec -M, réponse non
#     signée → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/radius_credentials.conf) :
# Secret déclaré pour l'adresse du poller :
#   RADIUS_SECRET="<secret partagé>"
# Facultatifs ; sans eux, simple test de vie par Status-Server :
#   RADIUS_USER="sonde"
#   RADIUS_PASS="<mot de passe>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_radius.sh 192.0.2.10
#
#   VLAN attendu dans la réponse :
#   ./check_radius.sh 192.0.2.10 -a 'Tunnel-Private-Group-Id:0 = "120"'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_radius.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=1812
seuil_warning=1000
seuil_critical=3000
signature=0
attribut=""
fichier_creds="/etc/centreon/radius_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur RADIUS (premier argument)
  -p  Port (défaut 1812)
  -w  Temps de réponse avant WARNING, en ms (défaut 1000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 3000)
  -M  Exiger une réponse signée par Message-Authenticator (faille BlastRADIUS,
      CVE-2024-3596)
  -a  Attribut qui doit figurer dans la réponse (Tunnel-Private-Group-Id:0 =
      "120")
  -C  Fichier d'identifiants (défaut /etc/centreon/radius_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:w:c:Ma:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        M) signature=1 ;;
        a) attribut="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in radclient timeout; do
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
[[ -n "${RADIUS_SECRET:-}" ]] || { echo "UNKNOWN - RADIUS_SECRET absent de ${fichier_creds}"; exit $UNKNOWN; }

prefixe="RADIUS ${hote}"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

secret=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$secret"' EXIT
printf '%s\n' "$RADIUS_SECRET" > "$secret"
if [[ -n "${RADIUS_USER:-}" ]]; then
    genre="auth"; demande=$(printf 'User-Name = "%s"\nUser-Password = "%s"\nNAS-Identifier = "supervision"\nMessage-Authenticator = 0x00\n' "${RADIUS_USER//\"/\\\"}" "${RADIUS_PASS//\"/\\\"}")
else
    genre="status"; demande="Message-Authenticator = 0x00"
fi
cible=$hote; [[ "$hote" == *:*:* ]] && cible="[${hote}]"
debut=$(date +%s%N)
reponse=$(timeout $((${delai%.*} * 2 + 2)) radclient -x -r 2 -t "${delai%.*}" -S "$secret" "${cible}:${port}" "$genre" <<< "$demande" 2>&1)
ms=$(( ($(date +%s%N) - debut) / 1000000 )); recu=$(sed -n '/^Received /,$p' <<< "$reponse")
if [[ -z "$recu" ]]; then
    raison=$(grep -iE 'no reply|no response|shared secret|invalid|error|refused|failed to' <<< "$reponse" | head -n 1 | sed 's/^([0-9]*) *//' | cut -c1-140)
    signaler $CRITICAL "aucune réponse valable (${raison:-délai dépassé}) : serveur arrêté, secret erroné ou poller non déclaré"
    conclure ""
fi
case $recu in
    *Access-Accept*) texte="compte de test accepté"; [[ "$genre" == "status" ]] && texte="serveur vivant" ;;
    *Accounting-Response*) texte="serveur vivant" ;;
    # Un refus est retardé exprès d'une seconde : son délai ne dit rien
    *Access-Reject*) ms=0; libelle="compte de test refusé"; [[ "$genre" == "status" ]] && libelle="test de vie refusé (Status-Server réglé autrement sur ce serveur)"; signaler $CRITICAL "${libelle}$(sed -nE 's/^\s*Reply-Message = "?([^"]*)"?.*/ (\1)/p' <<< "$recu" | head -n 1)"; texte="" ;;
    *) signaler $UNKNOWN "réponse inattendue : $(head -n 1 <<< "$recu" | cut -c1-120)"; texte="" ;;
esac
comparer "$ms" "$seuil_warning" "$seuil_critical" "réponse en ${ms} ms"
[[ -n "$attribut" ]] && ! grep -qF -- "$attribut" <<< "$recu" && signaler $CRITICAL "attribut absent de la réponse : ${attribut}"
(( signature == 1 )) && ! grep -q 'Message-Authenticator' <<< "$recu" && signaler $WARNING "réponse non signée, serveur exposé à la faille BlastRADIUS"
(( ms > 0 )) && mesure reponse "$ms" "ms" "$seuil_warning" "$seuil_critical"
conclure "${texte} en ${ms} ms$( [[ "$genre" == "status" ]] && echo " (aucune authentification testée)")"
