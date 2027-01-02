#!/usr/bin/env bash
# =============================================================================
# NOM         : check_vpn_split_tunnel.sh
# DESCRIPTION : Vérifie qu'un split-tunnel VPN par namespace réseau achemine
#               bien le trafic d'un domaine donné hors de la connexion locale,
#               et depuis le pays attendu
# USAGE       : check_vpn_split_tunnel.sh [-P <proxy_socks>] [-s <service_systemd>]
#               [-f <fichier_pac>] [-g <pays>] [-d <domaine>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Un split-tunnel échoue en silence. Si le tunnel tombe, deux cas, tous deux
#   invisibles sans supervision :
#     - le proxy ne répond plus : le domaine devient injoignable dans le
#       navigateur, sans explication ;
#     - le tunnel est remonté ailleurs : le trafic sort par une autre adresse
#       ou un autre pays que celui voulu.
#
#   La sonde emprunte le MÊME chemin que le navigateur — le proxy SOCKS — au
#   lieu d'inspecter le namespace. Elle n'a donc besoin d'aucun privilège, et
#   surtout elle valide le trajet réellement emprunté, pas seulement l'état
#   apparent des interfaces.
#
#   Quatre contrôles, du plus grave au plus mineur :
#     1. l'adresse publique vue à travers le proxy est-elle DIFFÉRENTE de celle
#        du poste ? Si elle est identique, le trafic ne passe plus par le
#        tunnel : CRITICAL.
#     2. le proxy répond-il ? Sans lui, le domaine est inaccessible : CRITICAL.
#     3. la sortie se fait-elle depuis le pays attendu ? CRITICAL.
#     4. le fichier PAC est-il présent et cohérent ? Sans lui, le navigateur
#        perd la règle d'aiguillage : WARNING.
# =============================================================================
# CONFIGURATION :
#
#   Aucune : la sonde n'utilise que le proxy SOCKS, joignable depuis l'hôte.
#   Exécution locale sur le poste, exposée par NRPE.
#
#   Dans /etc/nagios/nrpe.cfg :
#   command[check_vpn_split_tunnel]=/usr/lib/nagios/plugins/check_vpn_split_tunnel.sh -g US
#
#   Le poste étant éteint la nuit, l'hôte sera DOWN sur cette plage : prévoir
#   une période de contrôle adaptée dans Centreon plutôt que des notifications
#   nocturnes.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle standard (sortie attendue aux États-Unis) :
#   ./check_vpn_split_tunnel.sh -g US
#
#   Sur un autre proxy et un autre domaine :
#   ./check_vpn_split_tunnel.sh -P 203.0.113.131:1080 -d x.com -g US
#
#   Sans vérification du pays (tunnel seul) :
#   ./check_vpn_split_tunnel.sh
#
#   --- Intégration Centreon via NRPE ---
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -t 30 -c check_vpn_split_tunnel
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

# Valeurs par défaut
PROXY="203.0.113.131:1080"
SERVICE="vpn-x.service"
FICHIER_PAC="/home/supervision/vpn-x-proxy.pac"
PAYS_ATTENDU=""
DOMAINE="x.com"
TIMEOUT=15

usage() {
    echo "Usage: ${PROGNAME} [-P <proxy_socks>] [-s <service_systemd>] [-f <fichier_pac>]"
    echo "       [-g <pays>] [-d <domaine>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -P  Proxy SOCKS hôte:port (défaut: ${PROXY})"
    echo "  -s  Service systemd du tunnel (défaut: ${SERVICE})"
    echo "  -f  Fichier PAC à contrôler (défaut: ${FICHIER_PAC})"
    echo "  -g  Code pays ISO attendu en sortie, ex: US (défaut: non vérifié)"
    echo "  -d  Domaine dont le trafic est dévié (défaut: ${DOMAINE})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "P:s:f:g:d:t:h" opt; do
    case "${opt}" in
        P) PROXY="${OPTARG}" ;;
        s) SERVICE="${OPTARG}" ;;
        f) FICHIER_PAC="${OPTARG}" ;;
        g) PAYS_ATTENDU=$(echo "${OPTARG}" | tr '[:lower:]' '[:upper:]') ;;
        d) DOMAINE="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v curl &>/dev/null; then echo "UNKNOWN - Commande 'curl' introuvable"; exit $UNKNOWN; fi

# --- 1. Adresse publique à travers le proxy, comme le ferait le navigateur ----
IP_TUNNEL=$(curl -s --socks5-hostname "${PROXY}" -4 -m "${TIMEOUT}" \
    https://ipv4.icanhazip.com 2>/dev/null | tr -d '\r\n')

# --- 2. Adresse publique du poste, sans le proxy ------------------------------
IP_LOCALE=$(curl -s -4 -m 8 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\r\n')

# --- 3. État du service et du fichier PAC ------------------------------------
ETAT_SERVICE=$(timeout 10 systemctl is-active "${SERVICE}" 2>/dev/null)
PAC_OK=1
if [[ ! -r "${FICHIER_PAC}" ]]; then
    PAC_OK=0
elif ! grep -q "${DOMAINE}" "${FICHIER_PAC}" 2>/dev/null; then
    PAC_OK=0
fi

# --- 4. Pays de sortie --------------------------------------------------------
PAYS_REEL=""
PAYS_CONFORME=1
if [[ -n "${PAYS_ATTENDU}" ]] && [[ -n "${IP_TUNNEL}" ]] && [[ "${IP_TUNNEL}" != "${IP_LOCALE}" ]]; then
    PAYS_REEL=$(curl -s -m 10 "https://ipwho.is/${IP_TUNNEL}" 2>/dev/null \
        | sed -n 's/.*"country_code":"\([A-Z][A-Z]\)".*/\1/p')
    # Un service de géolocalisation muet ne doit pas fausser le verdict
    if [[ -n "${PAYS_REEL}" ]] && [[ "${PAYS_REEL}" != "${PAYS_ATTENDU}" ]]; then
        PAYS_CONFORME=0
    fi
fi

TUNNEL_ACTIF=0
[[ -n "${IP_TUNNEL}" ]] && [[ "${IP_TUNNEL}" != "${IP_LOCALE}" ]] && TUNNEL_ACTIF=1

PERFDATA="'tunnel_actif'=${TUNNEL_ACTIF} 'pays_conforme'=${PAYS_CONFORME} 'pac_present'=${PAC_OK} 'service_actif'=$([[ "${ETAT_SERVICE}" == "active" ]] && echo 1 || echo 0)"

# --- 5. Verdict ---------------------------------------------------------------
if [[ -z "${IP_TUNNEL}" ]]; then
    echo "CRITICAL - Proxy ${PROXY} injoignable : le trafic ${DOMAINE} n'a plus de chemin (service ${SERVICE} : ${ETAT_SERVICE:-inconnu}) | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ -z "${IP_LOCALE}" ]]; then
    echo "UNKNOWN - Adresse publique du poste indéterminable : comparaison impossible | ${PERFDATA}"
    exit $UNKNOWN
fi

if [[ "${IP_TUNNEL}" == "${IP_LOCALE}" ]]; then
    echo "CRITICAL - Le trafic ${DOMAINE} sort par l'adresse du poste (${IP_TUNNEL}) : le tunnel ne dévie plus rien | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${PAYS_CONFORME}" -eq 0 ]]; then
    echo "CRITICAL - Sortie depuis ${PAYS_REEL} au lieu de ${PAYS_ATTENDU} (${IP_TUNNEL}) : le tunnel ne suit plus le chemin prévu | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${ETAT_SERVICE}" != "active" ]]; then
    echo "WARNING - Tunnel fonctionnel (${IP_TUNNEL}) mais service ${SERVICE} en état « ${ETAT_SERVICE:-inconnu} » : il ne repartira pas au prochain démarrage | ${PERFDATA}"
    exit $WARNING
fi

if [[ "${PAC_OK}" -eq 0 ]]; then
    echo "WARNING - Tunnel fonctionnel (${IP_TUNNEL}) mais fichier PAC absent ou sans règle pour ${DOMAINE} : le navigateur n'aiguille plus | ${PERFDATA}"
    exit $WARNING
fi

SUFFIXE=""
[[ -n "${PAYS_ATTENDU}" ]] && [[ -n "${PAYS_REEL}" ]] && SUFFIXE=", pays ${PAYS_REEL} conforme"
[[ -n "${PAYS_ATTENDU}" ]] && [[ -z "${PAYS_REEL}" ]] && SUFFIXE=", pays non vérifiable (service de géolocalisation muet)"

echo "OK - ${DOMAINE} sort par ${IP_TUNNEL}, distincte du poste (${IP_LOCALE})${SUFFIXE} | ${PERFDATA}"
exit $OK
