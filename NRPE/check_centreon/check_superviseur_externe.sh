#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_superviseur_externe.sh
# Description : Surveille le serveur Centreon DEPUIS L'EXTÉRIEUR : lit le
#               fichier d'état publié chaque minute par battement_supervision.sh
#               et alerte s'il est injoignable, trop ancien ou en KO. Prévu pour
#               tourner hors de Centreon (tâche planifiée DSM d'un NAS, cron
#               d'une autre machine) avec un canal d'alerte indépendant
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_superviseur_externe.sh <url> [-a <minutes>]
#               [-d <minutes>] [-r <heures>] [-N] [-e <fichier_etat>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
#               (mode -N : 1 = un message doit partir, 0 = rien à envoyer)
# =============================================================================
# Le superviseur ne peut pas annoncer sa propre panne. Cette sonde est le
# chien de garde extérieur : elle ne dépend ni du moteur, ni de la base, ni du
# relais mail du serveur central. Trois façons de rater le battement :
#   - fichier injoignable (serveur éteint, réseau, httpd arrêté) ;
#   - fichier plus vieux que -a minutes (cron arrêté, disque plein) ;
#   - fichier en KO (moteur figé, broker, base, file mail bloquée).
# Une panne n'est retenue qu'au-delà de -d minutes : le redémarrage
# quotidien du serveur ne doit pas déclencher d'alerte.
#
# Mode -N (notification par tâche planifiée DSM, option « envoyer les
# détails d'exécution par e-mail uniquement en cas d'arrêt anormal ») :
# la sonde ne se termine en erreur, donc n'envoie de mail, qu'au début d'une
# panne confirmée, toutes les -r heures tant qu'elle dure, et une fois au
# rétablissement. Le reste du temps elle se termine à 0 et DSM se tait.
# Sans -N, les codes retour Nagios habituels s'appliquent (pour un second
# poller ou tout autre ordonnanceur).
#
# Les horloges des deux machines doivent être synchronisées (NTP) : l'âge du
# fichier est calculé avec l'heure locale.
# =============================================================================
# MISE EN PLACE
#
#   Le fichier lu n'existe pas dans Centreon : battement_supervision.sh l'écrit
#   chaque minute sur le serveur central. Les deux scripts vont ensemble.
#
#   Sur le serveur Centreon, publier le battement :
#   sudo install -o root -g root -m 755 battement_supervision.sh /usr/local/sbin/
#   echo '* * * * * root /usr/local/sbin/battement_supervision.sh' | sudo tee /etc/cron.d/battement-supervision
#
#   Sur l'autre machine, vérifier qu'il est lisible :
#   curl http://<ip_centreon>/etat_supervision.txt
#
#   Y copier la sonde dans /usr/local/bin/, puis la programmer toutes les
#   5 minutes, avec un mail qui ne passe pas par Centreon. Sous Linux, ligne
#   à mettre dans /etc/cron.d/superviseur-externe :
#   */5 * * * * root s=$(/usr/local/bin/check_superviseur_externe.sh http://<ip_centreon>/etat_supervision.txt -N -e /var/tmp/superviseur.etat) || echo "$s" | mail -s "Supervision Centreon" <adresse>
#
#   Sur un NAS Synology, tâche planifiée DSM (voir les exemples).
#
#   Essai sans rien arrêter, le battement étant jugé trop vieux aussitôt :
#   ./check_superviseur_externe.sh http://<ip_centreon>/etat_supervision.txt -a 0 -d 0 -e /tmp/essai.etat
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tâche planifiée DSM toutes les 5 minutes, en root :
#   bash /volume1/scripts/check_superviseur_externe.sh http://<ip_centreon>/etat_supervision.txt -N -e /volume1/scripts/.superviseur.etat
#
#   Contrôle Nagios classique depuis un autre poller :
#   $USER1$/check_superviseur_externe.sh http://$HOSTADDRESS$/etat_supervision.txt
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

url=""
age_max=5
duree_min=10
rappel=6
mode_notification=0
fichier_etat="/tmp/check_superviseur_externe.etat"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <url> [options]

  <url>  URL du fichier d'état publié par battement_supervision.sh (premier argument)
  -a  Âge maximal du fichier, en minutes (défaut 5)
  -d  Durée d'une panne avant de la retenir, en minutes (défaut 10)
  -r  Rappel tant que la panne dure, en heures (défaut 6, 0 pour aucun rappel)
  -N  Mode notification : code 1 seulement quand un message doit partir
  -e  Fichier d'état local (défaut /tmp/check_superviseur_externe.etat)
  -t  Délai HTTP en secondes (défaut 15)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    url=$1
    shift
fi

while getopts "a:d:r:Ne:t:h" opt; do
    case $opt in
        a) age_max="$OPTARG" ;;
        d) duree_min="$OPTARG" ;;
        r) rappel="$OPTARG" ;;
        N) mode_notification=1 ;;
        e) fichier_etat="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$url" ]] && { echo "UNKNOWN - URL du fichier d'état manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'URL doit être le premier argument)"; exit $UNKNOWN; }
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

maintenant=$(date +%s)
contenu=$(curl -fsS --max-time "$delai" "$url" 2>&1)
code_curl=$?

panne=""
if (( code_curl != 0 )); then
    panne="serveur de supervision injoignable ($(sed 's/^curl: ([0-9]*) //' <<< "$contenu" | head -1 | cut -c1-100))"
else
    horodatage=$(awk -F= '$1 == "horodatage" { print $2; exit }' <<< "$contenu")
    etat_distant=$(awk -F= '$1 == "etat" { print $2; exit }' <<< "$contenu")
    detail=$(awk -F= '$1 == "detail" { sub(/^detail=/, ""); print; exit }' <<< "$contenu")
    if [[ ! "$horodatage" =~ ^[0-9]+$ ]]; then
        panne="fichier d'état illisible"
    elif (( maintenant - horodatage > age_max * 60 )); then
        panne="battement arrêté depuis $(( (maintenant - horodatage) / 60 )) min (cron ou serveur figé)"
    elif [[ "$etat_distant" != "OK" ]]; then
        panne="chaîne de supervision en panne : ${detail:-sans détail}"
    fi
fi

# ── Mémoire entre deux passages : début de panne, dernier message envoyé ───
debut_panne=0
dernier_message=0
derniere_panne=""
if [[ -r "$fichier_etat" ]]; then
    debut_panne=$(awk -F= '$1 == "debut_panne" { print $2 }' "$fichier_etat")
    dernier_message=$(awk -F= '$1 == "dernier_message" { print $2 }' "$fichier_etat")
    derniere_panne=$(awk -F= '$1 == "panne" { sub(/^panne=/, ""); print }' "$fichier_etat")
fi
[[ "$debut_panne" =~ ^[0-9]+$ ]] || debut_panne=0
[[ "$dernier_message" =~ ^[0-9]+$ ]] || dernier_message=0

# Mémorise l'état de la panne pour le passage suivant
memoriser() {
    printf 'debut_panne=%s\ndernier_message=%s\npanne=%s\n' "$1" "$2" "$3" > "$fichier_etat" 2>/dev/null
}

if [[ -z "$panne" ]]; then
    if (( debut_panne > 0 && dernier_message > 0 )); then
        duree=$(( (maintenant - debut_panne) / 60 ))
        memoriser 0 0 ""
        echo "RETABLI - Supervision de nouveau opérationnelle après ${duree} min de panne (${derniere_panne})"
        (( mode_notification == 1 )) && exit 1
        exit $OK
    fi
    memoriser 0 0 ""
    echo "OK - Supervision opérationnelle : ${detail}"
    exit $OK
fi

(( debut_panne == 0 )) && debut_panne=$maintenant
duree=$(( (maintenant - debut_panne) / 60 ))

if (( maintenant - debut_panne < duree_min * 60 )); then
    memoriser "$debut_panne" "$dernier_message" "$panne"
    echo "OK - Anomalie depuis ${duree} min, pas encore retenue (seuil ${duree_min} min) : ${panne}"
    exit $OK
fi

envoyer=0
if (( dernier_message == 0 )); then
    envoyer=1
elif (( rappel > 0 && maintenant - dernier_message >= rappel * 3600 )); then
    envoyer=1
fi
(( envoyer == 1 )) && dernier_message=$maintenant
memoriser "$debut_panne" "$dernier_message" "$panne"

echo "CRITICAL - SUPERVISION EN PANNE depuis ${duree} min, aucune alerte Centreon ne part : ${panne}"
if (( mode_notification == 1 )); then
    (( envoyer == 1 )) && exit 1
    exit 0
fi
exit $CRITICAL
