#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_relais_ouvert.sh
# Description : Vérifie qu'un serveur de courrier refuse de relayer les
#               messages d'inconnus (relais ouvert), sans rien envoyer
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_relais_ouvert.sh <ip> [-p <n>] [-d <valeur>]
#               [-D <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un relais ouvert est exploité en quelques heures : la file enfle et l'adresse
# du serveur part en liste noire. L'erreur vient le plus souvent d'un réseau
# trop large dans mynetworks, ou d'une passerelle qui présente toutes les
# connexions sous sa propre adresse.
#
# La sonde s'arrête avant DATA : aucun message n'est envoyé. Le poller ne doit
# pas figurer parmi les réseaux autorisés, sinon le relais est normal pour lui
# et la sonde crie à tort.
#
# Contrôles :
#   - destinataire extérieur accepté pour un expéditeur inconnu → CRITICAL
#     (relais ouvert)
#   - destinataire extérieur accepté pour un expéditeur du domaine -d, sans
#     authentification → CRITICAL
#   - refus temporaire (4xx) sans rapport avec le relais → WARNING, essai non
#     concluant
#   - injoignable, ou réponse étrangère à SMTP → CRITICAL ; poller refusé dès
#     l'accueil → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_relais_ouvert.sh 192.0.2.10
#
#   Avec le domaine hébergé :
#   ./check_relais_ouvert.sh 192.0.2.10 -d exemple.fr
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_relais_ouvert.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=25
domaine=""
destinataire="sonde@example.org"
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur de courrier (premier argument)
  -p  Port (défaut 25)
  -d  Domaine local, pour vérifier aussi l'usurpation d'un expéditeur du
      domaine
  -D  Destinataire extérieur de l'essai (défaut sonde@example.org)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:d:D:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        d) domaine="$OPTARG" ;;
        D) destinataire="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Relais SMTP ${hote}"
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

timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$hote" "$port" 2>/dev/null || { echo "CRITICAL - ${prefixe} : port ${port} injoignable"; exit $CRITICAL; }
exec 3<>"/dev/tcp/${hote}/${port}"
# Envoie une commande et range la dernière ligne de la réponse dans « reponse »
dire() {
    [[ -n "$1" ]] && printf '%s\r\n' "$1" >&3
    reponse=""
    while IFS= read -r -t "$delai" reponse <&3; do
        reponse=${reponse%$'\r'}
        [[ "$reponse" =~ ^[0-9]{3}- ]] || break
    done
}
dire ""
case $reponse in
    220*) ;;
    5*|4*) echo "UNKNOWN - ${prefixe} : poller refusé à l'accueil (${reponse:0:100})"; exit $UNKNOWN ;;
    *) echo "CRITICAL - ${prefixe} : aucun accueil SMTP (${reponse:0:100})"; exit $CRITICAL ;;
esac
dire "EHLO sonde.example.com"
[[ "$reponse" == 250* ]] || dire "HELO sonde.example.com"
[[ "$reponse" == 250* ]] || { echo "UNKNOWN - ${prefixe} : présentation refusée (${reponse:0:100})"; exit $UNKNOWN; }
essais=0; refuses=0
expediteurs=("sonde@example.com")
[[ -n "$domaine" ]] && expediteurs+=("sonde@${domaine}")
for expediteur in "${expediteurs[@]}"; do
    essais=$((essais + 1))
    dire "MAIL FROM:<${expediteur}>"
    # Refuser l'expéditeur suffit : rien ne sera relayé pour lui
    [[ "$reponse" == 250* ]] && dire "RCPT TO:<${destinataire}>"
    case $reponse in
        # 454 4.7.1 « Relay access denied » : refus de relais par défaut de Postfix
        5*|4*" 4.7.1 "*|4*[Rr]"elay access denied"*) refuses=$((refuses + 1)) ;;
        25*) signaler $CRITICAL "relais ouvert : message de ${expediteur} vers ${destinataire} accepté" ;;
        4*) signaler $WARNING "essai non concluant pour ${expediteur} (${reponse:0:100})" ;;
        *) signaler $UNKNOWN "réponse inattendue pour ${expediteur} (${reponse:0:100})" ;;
    esac
    dernier=$reponse
    dire "RSET"
done
printf 'QUIT\r\n' >&3
exec 3>&-
mesure essais "$essais"
mesure essais_refuses "$refuses"
conclure "${refuses} essai(s) de relais refusé(s) sur ${essais} (${dernier:0:80})"
