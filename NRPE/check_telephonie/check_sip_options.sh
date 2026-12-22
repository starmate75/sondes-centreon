#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sip_options.sh
# Description : Envoie une requête SIP OPTIONS à un IPBX ou à un opérateur et
#               mesure sa réponse. Contrairement à un simple test de port, cela
#               prouve que la pile SIP répond réellement
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_sip_options.sh -H <serveur> [-P <port>] [-p <udp|tcp>]
#               [-d <domaine>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

serveur=""
port=5060
transport="udp"
domaine=""
seuil_warning=1
seuil_critical=3
libelle=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <serveur> [options]

  -H  Serveur SIP à interroger (obligatoire)
  -P  Port (défaut 5060)
  -p  Transport : udp (défaut) ou tcp
  -d  Domaine SIP si différent de l'adresse du serveur
  -w  Seuil warning sur le temps de réponse, en secondes (défaut 1)
  -c  Seuil critical (défaut 3)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 10)

Un serveur SIP sain répond 200 OK, mais 401, 403 ou 404 prouvent aussi que la
pile fonctionne : seule l'absence de réponse est une panne.
AIDE
}

while getopts "H:P:p:d:w:c:l:t:h" opt; do
    case $opt in
        H) serveur="$OPTARG" ;;
        P) port="$OPTARG" ;;
        p) transport="$OPTARG" ;;
        d) domaine="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$serveur" ]] && { echo "UNKNOWN - Serveur manquant (-H)"; exit $UNKNOWN; }
[[ "$transport" == "udp" || "$transport" == "tcp" ]] || { echo "UNKNOWN - Transport inconnu : ${transport} (udp, tcp)"; exit $UNKNOWN; }
[[ -z "$domaine" ]] && domaine="$serveur"
[[ -z "$libelle" ]] && libelle="SIP ${serveur}:${port}"

# Une requête OPTIONS conforme au RFC 3261, avec des identifiants uniques
appel_id="$(date +%s)-${RANDOM}@centreon"
etiquette="${RANDOM}${RANDOM}"
branche="z9hG4bK${RANDOM}${RANDOM}"
adresse_locale=$(ip route get 1.1.1.1 2>/dev/null | grep -oE 'src [0-9.]+' | awk '{print $2}')
[[ -z "$adresse_locale" ]] && adresse_locale="127.0.0.1"

requete="OPTIONS sip:${domaine} SIP/2.0\r
Via: SIP/2.0/${transport^^} ${adresse_locale}:5060;branch=${branche};rport\r
Max-Forwards: 70\r
From: <sip:supervision@${adresse_locale}>;tag=${etiquette}\r
To: <sip:${domaine}>\r
Call-ID: ${appel_id}\r
CSeq: 1 OPTIONS\r
Contact: <sip:supervision@${adresse_locale}:5060>\r
User-Agent: Centreon\r
Accept: application/sdp\r
Content-Length: 0\r
\r
"

debut=$(date +%s%N)
# Le premier datagramme suffit : nc attendrait en UDP la fin du délai avant de rendre la main
reponse=$(timeout "$delai" bash -c '
    exec 3<>"/dev/$1/$2/$3" || exit 1
    printf "%b" "$4" >&3
    dd bs=65535 count=1 <&3 2>/dev/null' _ "$transport" "$serveur" "$port" "$requete" 2>/dev/null | head -5)
fin=$(date +%s%N)
temps=$(awk -v d="$debut" -v f="$fin" 'BEGIN{ printf "%.3f", (f-d)/1000000000 }')

if [[ -z "$reponse" ]]; then
    echo "CRITICAL - ${libelle} : aucune réponse SIP en ${delai}s | 'temps_reponse'=${temps}s;${seuil_warning};${seuil_critical};0 'repond'=0;;;0;1"
    exit $CRITICAL
fi

statut=$(echo "$reponse" | grep -m1 -oE '^SIP/2\.0 [0-9]{3}' | grep -oE '[0-9]{3}$')
if [[ -z "$statut" ]]; then
    echo "CRITICAL - ${libelle} : réponse non conforme au protocole SIP | 'temps_reponse'=${temps}s;${seuil_warning};${seuil_critical};0 'repond'=0;;;0;1"
    exit $CRITICAL
fi

libelle_statut=$(echo "$reponse" | grep -m1 -oE '^SIP/2\.0 [0-9]{3} .*' | cut -c9- | tr -d '\r' | cut -c1-60)
perfdata="'temps_reponse'=${temps}s;${seuil_warning};${seuil_critical};0 'repond'=1;;;0;1 'code_sip'=${statut};;;0"

# 5xx et 6xx traduisent une pile en difficulté ; 4xx reste une réponse valide
if [[ "$statut" -ge 500 ]]; then
    echo "CRITICAL - ${libelle} : réponse ${libelle_statut} | ${perfdata}"
    exit $CRITICAL
fi

if awk -v v="$temps" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : réponse ${statut} en ${temps}s | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$temps" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : réponse ${statut} en ${temps}s | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${libelle_statut} en ${temps}s | ${perfdata}"
exit $OK
