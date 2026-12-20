#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_smtp_imap.sh
# Description : Contrôle la disponibilité et l'authentification d'un service de
#               messagerie SMTP, IMAP ou POP3, chiffrement compris, et mesure le
#               temps de réponse de la bannière
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_smtp_imap.sh -H <serveur> -p <smtp|imap|pop3>
#               [-P <port>] [-S] [-u <utilisateur>] [-w <motdepasse>]
#               [-W <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

serveur=""
protocole="smtp"
port=""
chiffrement=0
utilisateur=""
motdepasse=""
seuil_warning=2
seuil_critical=5
libelle=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <serveur> -p <protocole> [options]

  -H  Serveur de messagerie (obligatoire)
  -p  Protocole : smtp (défaut), imap, pop3
  -P  Port (défaut : 25 smtp, 143 imap, 110 pop3 ; 465/993/995 avec -S)
  -S  Se connecter directement en TLS
  -u  Utilisateur, pour tester l'authentification
  -w  Mot de passe associé
  -W  Seuil warning sur le temps de réponse, en secondes (défaut 2)
  -c  Seuil critical (défaut 5)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)

L'authentification n'est tentée que si -u et -w sont fournis.
AIDE
}

while getopts "H:p:P:u:w:W:c:l:t:Sh" opt; do
    case $opt in
        H) serveur="$OPTARG" ;;
        p) protocole="$OPTARG" ;;
        P) port="$OPTARG" ;;
        S) chiffrement=1 ;;
        u) utilisateur="$OPTARG" ;;
        w) motdepasse="$OPTARG" ;;
        W) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$serveur" ]] && { echo "UNKNOWN - Serveur manquant (-H)"; exit $UNKNOWN; }

if [[ -z "$port" ]]; then
    case "$protocole" in
        smtp) [[ $chiffrement -eq 1 ]] && port=465 || port=25 ;;
        imap) [[ $chiffrement -eq 1 ]] && port=993 || port=143 ;;
        pop3) [[ $chiffrement -eq 1 ]] && port=995 || port=110 ;;
        *) echo "UNKNOWN - Protocole inconnu : ${protocole} (smtp, imap, pop3)"; exit $UNKNOWN ;;
    esac
fi
[[ -z "$libelle" ]] && libelle="${protocole^^} ${serveur}:${port}"

if [[ $chiffrement -eq 1 ]]; then
    command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl requis pour une connexion chiffrée"; exit $UNKNOWN; }
    # -no_ign_eof ferait quitter openssl dès la fin de l'entrée, avant la réponse du serveur
    connexion() { timeout "$delai" openssl s_client -connect "${serveur}:${port}" -quiet 2>/dev/null; }
else
    command -v nc >/dev/null 2>&1 || { echo "UNKNOWN - nc requis (paquet netcat-openbsd)"; exit $UNKNOWN; }
    connexion() { timeout "$delai" nc -w "$delai" "$serveur" "$port" 2>/dev/null; }
fi

# Les commandes de sortie diffèrent selon le protocole
case "$protocole" in
    smtp) commandes=$'QUIT\r\n';    attendu='^220' ;;
    imap) commandes=$'a LOGOUT\r\n'; attendu='^\* OK' ;;
    pop3) commandes=$'QUIT\r\n';    attendu='^\+OK' ;;
esac

debut=$(date +%s%N)
reponse=$(printf '%b' "$commandes" | connexion | head -3)
fin=$(date +%s%N)
temps=$(awk -v d="$debut" -v f="$fin" 'BEGIN{ printf "%.3f", (f-d)/1000000000 }')

if [[ -z "$reponse" ]]; then
    echo "CRITICAL - ${libelle} : aucune bannière reçue | 'temps_reponse'=${temps}s;${seuil_warning};${seuil_critical};0"
    exit $CRITICAL
fi
if ! echo "$reponse" | grep -qE "$attendu"; then
    echo "CRITICAL - ${libelle} : bannière inattendue — $(echo "$reponse" | head -1 | cut -c1-120) | 'temps_reponse'=${temps}s;${seuil_warning};${seuil_critical};0"
    exit $CRITICAL
fi

banniere=$(echo "$reponse" | head -1 | cut -c1-90)
perfdata="'temps_reponse'=${temps}s;${seuil_warning};${seuil_critical};0"

if [[ -n "$utilisateur" && -n "$motdepasse" ]]; then
    case "$protocole" in
        imap)
            sortie_auth=$(printf 'a LOGIN %s %s\r\na LOGOUT\r\n' "$utilisateur" "$motdepasse" | connexion | head -10)
            if echo "$sortie_auth" | grep -qE '^a OK'; then
                authentification="authentification réussie"
            else
                echo "CRITICAL - ${libelle} : authentification refusée pour ${utilisateur} | ${perfdata}"
                exit $CRITICAL
            fi
            ;;
        pop3)
            sortie_auth=$(printf 'USER %s\r\nPASS %s\r\nQUIT\r\n' "$utilisateur" "$motdepasse" | connexion | head -10)
            if [[ $(echo "$sortie_auth" | grep -c '^+OK') -ge 3 ]]; then
                authentification="authentification réussie"
            else
                echo "CRITICAL - ${libelle} : authentification refusée pour ${utilisateur} | ${perfdata}"
                exit $CRITICAL
            fi
            ;;
        smtp)
            # AUTH PLAIN transmet utilisateur et mot de passe encodés en base64
            jeton=$(printf '\0%s\0%s' "$utilisateur" "$motdepasse" | base64 -w0)
            sortie_auth=$(printf 'EHLO centreon\r\nAUTH PLAIN %s\r\nQUIT\r\n' "$jeton" | connexion | head -20)
            if echo "$sortie_auth" | grep -qE '^235'; then
                authentification="authentification réussie"
            else
                echo "CRITICAL - ${libelle} : authentification refusée pour ${utilisateur} | ${perfdata}"
                exit $CRITICAL
            fi
            ;;
    esac
fi

if awk -v v="$temps" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : bannière reçue en ${temps}s | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$temps" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : bannière reçue en ${temps}s | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${temps}s${authentification:+, ${authentification}} — ${banniere} | ${perfdata}"
exit $OK
