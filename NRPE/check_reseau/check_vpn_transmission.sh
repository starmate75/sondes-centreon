#!/usr/bin/env bash
# =============================================================================
# NOM         : check_vpn_transmission.sh
# DESCRIPTION : Vérifie qu'un client BitTorrent conteneurisé sort bien par son
#               tunnel VPN et non par la connexion du domicile (fuite d'IP)
# USAGE       : check_vpn_transmission.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               [-i <ip_a_ne_pas_voir>] [-P <port_rpc>] [-g <pays>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Une fuite VPN est SILENCIEUSE : les téléchargements continuent, rien ne
#   signale que le trafic passe désormais par l'adresse du domicile. Le risque
#   est réel et immédiat.
#
#   Quatre contrôles, du plus grave au plus mineur :
#     1. l'IP publique vue depuis le tunnel est-elle DIFFÉRENTE de celle du
#        domicile ? Si elle est identique, le trafic fuit : CRITICAL.
#     2. le conteneur VPN est-il « healthy » ? Son test de santé vérifie la
#        connectivité À TRAVERS le tunnel ; s'il échoue, le VPN est tombé.
#     3. la sortie se fait-elle depuis le PAYS attendu ? Quand un seul serveur
#        est configuré, en dur dans le fichier OpenVPN, aucun basculement
#        légitime n'est possible : un autre pays signale que le trafic ne suit
#        plus le chemin prévu. CRITICAL.
#     4. le client BitTorrent répond-il sur son port RPC ?
#
#   Sans option -i, l'adresse du domicile est déterminée automatiquement : la
#   sonde interroge un service public depuis le poller, qui sort par la même
#   connexion que la maison.
# =============================================================================
# CONFIGURATION :
#
#   Accès en lecture via une clé SSH VERROUILLÉE sur
#   collecteur_supervision.sh, dont la fiche détaille la mise en place.
#   Sur le NAS, dans ~/.ssh/authorized_keys :
#
#   command="/volume1/docker/_scripts/collecteur_supervision.sh",
#   no-agent-forwarding,no-port-forwarding,no-pty,no-user-rc,
#   no-X11-forwarding ssh-ed25519 AAAA... centreon-engine@centreon
#
#   Le mot-clé « vpn » renvoie trois lignes :
#     sante=healthy | ip_tunnel=<ip> | transmission=healthy
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Détection automatique de l'IP du domicile :
#   ./check_vpn_transmission.sh -N 192.0.2.198
#
#   Avec vérification du pays de sortie (code ISO) :
#   ./check_vpn_transmission.sh -N 192.0.2.198 -g CH
#
#   Avec une IP de référence explicite (utile si le poller sort ailleurs) :
#   ./check_vpn_transmission.sh -N 192.0.2.198 -i 203.0.113.10
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_vpn_transmission.sh -N $HOSTADDRESS$ -g $_SERVICEPAYS$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly PROGNAME="${0##*/}"

# Valeurs par défaut
NAS=""
USER_SSH="supervision"
PORT_SSH=22
IP_DOMICILE=""
PORT_RPC=9091
PAYS_ATTENDU=""
TIMEOUT=15

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]"
    echo "       [-i <ip_a_ne_pas_voir>] [-P <port_rpc>] [-g <pays>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  Hôte hébergeant les conteneurs (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -i  IP publique du domicile (défaut: détectée automatiquement)"
    echo "  -P  Port RPC du client BitTorrent (défaut: ${PORT_RPC})"
    echo "  -g  Code pays ISO attendu en sortie, ex: CH (défaut: non vérifié)"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:i:P:g:t:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        i) IP_DOMICILE="${OPTARG}" ;;
        P) PORT_RPC="${OPTARG}" ;;
        g) PAYS_ATTENDU=$(echo "${OPTARG}" | tr '[:lower:]' '[:upper:]') ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v curl &>/dev/null; then echo "UNKNOWN - Commande 'curl' introuvable"; exit $UNKNOWN; fi
[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }

# --- 1. État du tunnel, lu sur l'hôte ----------------------------------------
ETAT=$(timeout 25 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" vpn 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (clé SSH verrouillée absente ?)"; exit $UNKNOWN; }

SANTE_VPN=$(echo "${ETAT}"   | grep '^sante='        | cut -d= -f2)
IP_TUNNEL=$(echo "${ETAT}"   | grep '^ip_tunnel='    | cut -d= -f2)
SANTE_TORRENT=$(echo "${ETAT}" | grep '^transmission=' | cut -d= -f2)

# --- 2. Adresse du domicile ---------------------------------------------------
if [[ -z "${IP_DOMICILE}" ]]; then
    IP_DOMICILE=$(curl -s -4 -m 8 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\r\n')
fi

# --- 3. Le client BitTorrent répond-il ? --------------------------------------
CODE_RPC=$(curl -s -m "${TIMEOUT}" -o /dev/null -w "%{http_code}" \
    "http://${NAS}:${PORT_RPC}/transmission/rpc" 2>/dev/null)
# 401/409 signifient que le service répond (authentification ou jeton attendu)
RPC_VIVANT=0
case "${CODE_RPC}" in 200|401|409) RPC_VIVANT=1 ;; esac

FUITE=0
[[ -n "${IP_TUNNEL}" ]] && [[ -n "${IP_DOMICILE}" ]] && [[ "${IP_TUNNEL}" == "${IP_DOMICILE}" ]] && FUITE=1

# --- 4. Pays de sortie ---------------------------------------------------------
# Interrogé seulement si un pays est attendu : évite un appel externe inutile.
PAYS_REEL=""
PAYS_CONFORME=1
if [[ -n "${PAYS_ATTENDU}" ]] && [[ -n "${IP_TUNNEL}" ]] && [[ "${FUITE}" -eq 0 ]]; then
    PAYS_REEL=$(curl -s -m 10 "https://ipwho.is/${IP_TUNNEL}" 2>/dev/null \
        | sed -n 's/.*"country_code":"\([A-Z][A-Z]\)".*/\1/p')
    # Un service de géolocalisation indisponible ne doit pas fausser le verdict
    if [[ -n "${PAYS_REEL}" ]] && [[ "${PAYS_REEL}" != "${PAYS_ATTENDU}" ]]; then
        PAYS_CONFORME=0
    fi
fi

PERFDATA="'fuite_ip'=${FUITE};;1;0 'vpn_actif'=$([[ "${SANTE_VPN}" == "healthy" ]] && echo 1 || echo 0) 'rpc_vivant'=${RPC_VIVANT} 'pays_conforme'=${PAYS_CONFORME}"

# --- 4. Verdict ---------------------------------------------------------------
if [[ "${FUITE}" -eq 1 ]]; then
    echo "CRITICAL - FUITE VPN : le trafic sort par l'adresse du domicile (${IP_TUNNEL}) - couper le client BitTorrent immédiatement | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ -z "${IP_TUNNEL}" ]]; then
    echo "CRITICAL - Aucune adresse publique obtenue depuis le tunnel : VPN probablement coupé (santé du conteneur : ${SANTE_VPN:-inconnue}) | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${SANTE_VPN}" != "healthy" ]]; then
    echo "CRITICAL - Conteneur VPN en état « ${SANTE_VPN:-inconnu} » : la connectivité à travers le tunnel a échoué | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${PAYS_CONFORME}" -eq 0 ]]; then
    echo "CRITICAL - Sortie depuis ${PAYS_REEL} au lieu de ${PAYS_ATTENDU} (${IP_TUNNEL}) : le trafic ne suit plus le tunnel prévu | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ -z "${IP_DOMICILE}" ]]; then
    echo "WARNING - Tunnel actif (${IP_TUNNEL}) mais adresse du domicile indéterminable : comparaison impossible, fuite non vérifiable | ${PERFDATA}"
    exit $WARNING
fi

if [[ "${SANTE_TORRENT}" != "healthy" ]] || [[ "${RPC_VIVANT}" -eq 0 ]]; then
    echo "WARNING - Tunnel actif (${IP_TUNNEL}) mais client BitTorrent en état « ${SANTE_TORRENT:-inconnu} », RPC $([[ "${RPC_VIVANT}" -eq 1 ]] && echo joignable || echo injoignable) | ${PERFDATA}"
    exit $WARNING
fi

# Le pays n'apparaît que s'il a réellement pu être vérifié
SUFFIXE=""
[[ -n "${PAYS_ATTENDU}" ]] && [[ -n "${PAYS_REEL}" ]] && SUFFIXE=", pays ${PAYS_REEL} conforme"
[[ -n "${PAYS_ATTENDU}" ]] && [[ -z "${PAYS_REEL}" ]] && SUFFIXE=", pays non vérifiable (service de géolocalisation muet)"

echo "OK - Trafic protégé : sortie par ${IP_TUNNEL}, distincte du domicile (${IP_DOMICILE})${SUFFIXE} | ${PERFDATA}"
exit $OK
