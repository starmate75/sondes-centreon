#!/usr/bin/env bash
# =============================================================================
# NOM         : check_synology_echecs_connexion.sh
# DESCRIPTION : Compte les échecs de connexion DSM d'un NAS Synology (interface
#               web, SSH, FTP, WebDAV...) sur une fenêtre glissante, afin de
#               détecter une attaque par force brute ou par bourrage
#               d'identifiants. Remonte le nombre d'échecs et les IP fautives.
# USAGE       : check_synology_echecs_connexion.sh -H <host> [-u <user_ssh>]
#               [-S <port_ssh>] [-m <minutes>] [-w <warn>] [-c <crit>]
#               [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Les échecs de connexion répétés sur un NAS — surtout un NAS joignable de
#   l'extérieur — signent une tentative d'intrusion. Le journal DSM les
#   enregistre pour TOUS les services (interface web, SSH, FTP, WebDAV...),
#   avec l'IP source et le protocole ; c'est une source bien plus complète que
#   le seul /var/log/auth.log (qui ne voit que SSH).
#
#   La lecture se fait par une clé SSH VERROUILLÉE sur le NAS, via un
#   collecteur qui n'accepte qu'une liste fermée de mots-clés en lecture seule
#   (ici « echecs-connexion »). La sonde ne peut donc rien faire d'autre que
#   lire ce compteur : aucune commande arbitraire n'est possible.
#
#   Les IP affichées sont celles vues par le NAS. Un accès au nom externe
#   depuis le LAN traverse le NAT de la box et apparaît sous son adresse.
# =============================================================================
# CÔTÉ NAS (prérequis) :
#
#   Le collecteur /volume1/docker/_scripts/collecteur_supervision.sh doit
#   accepter le mot-clé « echecs-connexion », qui renvoie une ligne par échec
#   des 30 derniers jours au format :  time|username|ip|protocole
#   La clé publique du poller doit être installée dans le authorized_keys du
#   compte SSH, forcée sur ce collecteur.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   NAS principal, fenêtre de 7 jours, seuils 5 / 15 :
#   ./check_synology_echecs_connexion.sh -H 192.0.2.198 -w 5 -c 15
#
#   NAS de sauvegarde, fenêtre de 24 h, seuils plus stricts :
#   ./check_synology_echecs_connexion.sh -H 192.0.2.125 -m 1440 -w 3 -c 10
#
#   IMPORTANT : la fenêtre (-m) doit couvrir l'intervalle de contrôle du
#   service dans Centreon, sinon des échecs passent entre deux exécutions.
#   Maximum utile : 30 jours (le collecteur ne remonte pas au-delà).
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_synology_echecs_connexion.sh -H $HOSTADDRESS$ -m $_SERVICEFENETRE$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

# Valeurs par défaut
HOST=""
USER_SSH="supervision"
PORT_SSH=22
FENETRE=10080          # minutes (7 jours) — cohérent avec la sonde Authentik
WARN=5
CRIT=15
TIMEOUT=15

usage() {
    echo "Usage: ${PROGNAME} -H <host> [-u <user_ssh>] [-S <port_ssh>]"
    echo "       [-m <minutes>] [-w <warn>] [-c <crit>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -H  Hôte NAS Synology (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -m  Fenêtre d'analyse en minutes (défaut: ${FENETRE} = 7 jours, max 30 jours)"
    echo "  -w  Seuil WARNING échecs sur la fenêtre (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL échecs sur la fenêtre (défaut: ${CRIT})"
    echo "  -t  Timeout SSH en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "H:u:S:m:w:c:t:h" opt; do
    case "${opt}" in
        H) HOST="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        m) FENETRE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${HOST}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

# --- Récupération des échecs via le collecteur verrouillé ---------------------
BRUT=$(timeout 45 ssh -o ConnectTimeout="${TIMEOUT}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${HOST}" echecs-connexion 2>/dev/null)
CODE_SSH=$?

if [[ "${CODE_SSH}" -ne 0 ]]; then
    echo "UNKNOWN - NAS ${HOST} injoignable ou collecteur SSH indisponible (code ${CODE_SSH})"
    exit $UNKNOWN
fi

# --- Comptage sur la fenêtre + agrégation par IP -----------------------------
CUTOFF=$(( $(date +%s) - FENETRE * 60 ))

LECTURE=$(printf '%s\n' "${BRUT}" | awk -F'|' -v cutoff="${CUTOFF}" '
    NF >= 4 && $1 >= cutoff {
        total++
        ip = ($3 == "" ? "inconnue" : $3)
        cnt[ip]++
    }
    END {
        top = ""
        for (i in cnt) {
            if (cnt[i] > maxv) { maxv = cnt[i]; top = i }
        }
        # deuxieme IP la plus frequente pour le contexte
        printf "%d|%d|%s|%d", total+0, length(cnt), (top == "" ? "-" : top), maxv+0
    }')

NB_ECHECS="${LECTURE%%|*}"
RESTE="${LECTURE#*|}"
NB_IP="${RESTE%%|*}"
RESTE="${RESTE#*|}"
IP_TOP="${RESTE%%|*}"
IP_TOP_NB="${RESTE##*|}"

[[ -z "${NB_ECHECS}" ]] && NB_ECHECS=0
[[ -z "${NB_IP}" ]] && NB_IP=0

JOURS=$(( FENETRE / 1440 ))
FENETRE_TXT="${FENETRE} min"
[[ "${JOURS}" -ge 1 ]] && FENETRE_TXT="${JOURS} j"

DETAIL=""
[[ "${NB_ECHECS}" -gt 0 ]] && DETAIL=" — ${NB_IP} IP distincte(s), la plus active : ${IP_TOP} (${IP_TOP_NB})"

PERFDATA="'echecs'=${NB_ECHECS};${WARN};${CRIT};0; 'ip_distinctes'=${NB_IP};;;0;"

# --- Verdict -----------------------------------------------------------------
if [[ "${NB_ECHECS}" -ge "${CRIT}" ]]; then
    echo "CRITICAL - ${NB_ECHECS} échec(s) de connexion sur ${HOST} (${FENETRE_TXT})${DETAIL} | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${NB_ECHECS}" -ge "${WARN}" ]]; then
    echo "WARNING - ${NB_ECHECS} échec(s) de connexion sur ${HOST} (${FENETRE_TXT})${DETAIL} | ${PERFDATA}"
    exit $WARNING
fi

echo "OK - ${NB_ECHECS} échec(s) de connexion sur ${HOST} (${FENETRE_TXT}) | ${PERFDATA}"
exit $OK
