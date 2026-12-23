#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mail_bout_en_bout.sh
# Description : Envoie un message par SMTP puis vérifie sa réception en IMAP, et
#               mesure le temps de bout en bout. Répond à « le courrier passe-t-il
#               vraiment ? », là où un contrôle de port ne dit rien de la chaîne
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_mail_bout_en_bout.sh -S <smtp> -I <imap> -f <expediteur>
#               -d <destinataire> -u <utilisateur> -p <motdepasse>
#               [-P <port_smtp>] [-Q <port_imap>] [-a <attente>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

serveur_smtp=""
serveur_imap=""
expediteur=""
destinataire=""
utilisateur=""
motdepasse=""
port_smtp=587
port_imap=993
attente_max=40
seuil_warning=20
seuil_critical=40
libelle="Chaîne de messagerie"
delai=15

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -S <smtp> -I <imap> -f <expediteur> -d <destinataire> -u <utilisateur> -p <motdepasse> [options]

  -S  Serveur SMTP d'envoi (obligatoire)
  -I  Serveur IMAP de réception (obligatoire)
  -f  Adresse expéditrice (obligatoire)
  -d  Adresse destinataire (obligatoire)
  -u  Utilisateur pour SMTP et IMAP (obligatoire)
  -p  Mot de passe (obligatoire)
  -P  Port SMTP (défaut 587, STARTTLS)
  -Q  Port IMAP (défaut 993, TLS)
  -a  Attente maximale de réception, en secondes (défaut 40)
  -w  Seuil warning sur le délai d'acheminement (défaut 20)
  -c  Seuil critical (défaut 40)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum de l'envoi SMTP, en secondes (défaut 15)

Le message porte un identifiant unique pour être retrouvé sans ambiguïté, et
il est supprimé de la boîte après vérification.
AIDE
}

while getopts "S:I:f:d:u:p:P:Q:a:w:c:l:t:h" opt; do
    case $opt in
        S) serveur_smtp="$OPTARG" ;;
        I) serveur_imap="$OPTARG" ;;
        f) expediteur="$OPTARG" ;;
        d) destinataire="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        P) port_smtp="$OPTARG" ;;
        Q) port_imap="$OPTARG" ;;
        a) attente_max="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

for obligatoire in serveur_smtp serveur_imap expediteur destinataire utilisateur motdepasse; do
    [[ -z "${!obligatoire}" ]] && { echo "UNKNOWN - Paramètre obligatoire manquant : ${obligatoire}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

# curl sait parler SMTP et IMAP : inutile de bricoler le protocole à la main
identifiant="centreon-$(date +%s)-${RANDOM}"
message=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
trap 'rm -f "$message"' EXIT

cat > "$message" <<COURRIEL
From: ${expediteur}
To: ${destinataire}
Subject: ${identifiant}
Date: $(date -R)

Message de contrôle émis par la supervision. Identifiant : ${identifiant}
COURRIEL

debut=$(date +%s)
envoi=$(timeout "$delai" curl -s -S --max-time "$delai" \
    --url "smtp://${serveur_smtp}:${port_smtp}" --ssl-reqd \
    --mail-from "$expediteur" --mail-rcpt "$destinataire" \
    --config <(option_curl user "${utilisateur}:${motdepasse}") --upload-file "$message" 2>&1)
code=$?

if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : envoi SMTP en échec ($(echo "$envoi" | head -1 | cut -c1-140))"
    exit $CRITICAL
fi

# La réception n'est pas instantanée : on interroge la boîte jusqu'à l'attente maximale
trouve=0
identifiant_message=""
while [[ $(( $(date +%s) - debut )) -lt "$attente_max" ]]; do
    sleep 5
    recherche=$(timeout 8 curl -s -S --max-time 8 \
        --url "imaps://${serveur_imap}:${port_imap}/INBOX" \
        --config <(option_curl user "${utilisateur}:${motdepasse}") \
        --request "SEARCH HEADER Subject ${identifiant}" 2>/dev/null)
    identifiant_message=$(echo "$recherche" | grep -oE '[0-9]+' | tail -1)
    if [[ -n "$identifiant_message" ]]; then
        trouve=1
        break
    fi
done

duree=$(( $(date +%s) - debut ))
perfdata="'duree_acheminement'=${duree}s;${seuil_warning};${seuil_critical};0 'recu'=${trouve};;;0;1"

if [[ "$trouve" -eq 0 ]]; then
    echo "CRITICAL - ${libelle} : message émis mais non reçu après ${attente_max}s | ${perfdata}"
    exit $CRITICAL
fi

# Nettoyage : le message de contrôle ne doit pas s'accumuler dans la boîte
timeout 5 curl -s --max-time 5 \
    --url "imaps://${serveur_imap}:${port_imap}/INBOX" \
    --config <(option_curl user "${utilisateur}:${motdepasse}") \
    --request "STORE ${identifiant_message} +Flags \\Deleted" >/dev/null 2>&1
timeout 5 curl -s --max-time 5 \
    --url "imaps://${serveur_imap}:${port_imap}/INBOX" \
    --config <(option_curl user "${utilisateur}:${motdepasse}") --request "EXPUNGE" >/dev/null 2>&1

if [[ "$duree" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : message acheminé en ${duree}s | ${perfdata}"
    exit $CRITICAL
elif [[ "$duree" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : message acheminé en ${duree}s | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : message acheminé en ${duree}s de bout en bout | ${perfdata}"
exit $OK
