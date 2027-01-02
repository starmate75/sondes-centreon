#!/usr/bin/env bash
# =============================================================================
# NOM         : check_cluster_synology.sh
# DESCRIPTION : Vérifie la liaison entre les hôtes d'un cluster Synology Virtual
#               Machine Manager sur leur lien dédié, et la présence des règles
#               de pare-feu qui l'autorisent
# USAGE       : check_cluster_synology.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               [-r <reseau_attendu>] [-w <warn_ports_ko>] [-c <crit_ports_ko>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Le cluster VMM ne communique PAS par le LAN mais par un lien dédié entre
#   les hôtes. Les services (etcd, libvirtd, redis, réplication) n'écoutent que
#   sur cette interface. Une règle de pare-feu posée sur le LAN sans penser à
#   ce lien coupe le cluster en silence : les VM continuent de tourner, mais la
#   migration, la réplication et la gestion centralisée échouent.
#
#   C'est arrivé : un durcissement du pare-feu avait omis le
#   réseau du lien dédié, et VMM signalait huit services indisponibles sans
#   qu'aucune sonde ne le remonte.
#
#   La sonde teste la connectivité RÉELLE port par port depuis un hôte vers
#   l'autre, et vérifie en complément que la règle de pare-feu autorisant le
#   lien est toujours présente — pour alerter avant même la rupture.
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
#   Mots-clés utilisés : « cluster » (une ligne <port>=ok|ko par port testé)
#   et « pare-feu » (règles de la chaîne INPUT_FIREWALL).
#
#   Ports contrôlés : 2380 (etcd), 2385 (informations du cluster),
#   5001 (gestion centralisée), 16509 (machines virtuelles), 3264 (stockage
#   distant), 5566 (réplication). Volontairement absents : 2379 (etcd n'expose
#   que le port pair), 30300 (relais VNC lié à la boucle locale), 16514 et
#   30200-30299 (ouverts seulement à la demande).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle standard :
#   ./check_cluster_synology.sh -N 192.0.2.198
#
#   Avec vérification d'un autre réseau de liaison :
#   ./check_cluster_synology.sh -N 192.0.2.198 -r 192.0.2.0/24
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cluster_synology.sh -N $HOSTADDRESS$ -r $_SERVICERESEAU$ -w $_SERVICEWARNING$ -c $_SERVICECRITICAL$
# =============================================================================

# Codes retour Nagios
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

# Valeurs par défaut
NAS=""
USER_SSH="supervision"
PORT_SSH=22
RESEAU="192.0.2.0/24"
WARN=1
CRIT=2

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]"
    echo "       [-r <reseau_attendu>] [-w <warn_ports_ko>] [-c <crit_ports_ko>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  Hôte du cluster interrogé (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -r  Réseau du lien dédié attendu dans le pare-feu (défaut: ${RESEAU})"
    echo "  -w  Seuil WARNING nombre de ports injoignables (défaut: ${WARN})"
    echo "  -c  Seuil CRITICAL nombre de ports injoignables (défaut: ${CRIT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:r:w:c:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        r) RESEAU="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}" ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }

interroger() {
    timeout 15 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
        -p "${PORT_SSH}" "${USER_SSH}@${NAS}" "$1" 2>/dev/null
}

# --- 1. Connectivité réelle entre les hôtes -----------------------------------
PORTS=$(interroger cluster)
[[ -z "${PORTS}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (clé SSH verrouillée absente ?)"; exit $UNKNOWN; }

NB_TOTAL=$(echo "${PORTS}" | grep -c '=')
NB_KO=$(echo "${PORTS}" | grep -c '=ko')
LISTE_KO=$(echo "${PORTS}" | grep '=ko' | cut -d= -f1 | tr '\n' ' ' | sed 's/ $//')
NB_OK=$(( NB_TOTAL - NB_KO ))

# --- 2. Règle de pare-feu autorisant le lien ----------------------------------
REGLES=$(interroger pare-feu)
REGLE_PRESENTE=1
FILTRAGE_ACTIF=0
if [[ -n "${REGLES}" ]]; then
    echo "${REGLES}" | grep -q -- "-j DROP" && FILTRAGE_ACTIF=1
    # La règle n'est nécessaire que si la chaîne filtre réellement
    if [[ "${FILTRAGE_ACTIF}" -eq 1 ]]; then
        echo "${REGLES}" | grep -q -- "${RESEAU}" || REGLE_PRESENTE=0
    fi
fi

PERFDATA="'ports_injoignables'=${NB_KO};${WARN};${CRIT};0 'ports_joignables'=${NB_OK} 'regle_pare_feu'=${REGLE_PRESENTE}"

# --- 3. Verdict ---------------------------------------------------------------
if [[ "${NB_KO}" -ge "${CRIT}" ]]; then
    SORTIE="CRITICAL - ${NB_KO}/${NB_TOTAL} port(s) du cluster injoignable(s) : ${LISTE_KO}"
    [[ "${REGLE_PRESENTE}" -eq 0 ]] && SORTIE="${SORTIE} - la règle autorisant ${RESEAU} est ABSENTE du pare-feu"
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
fi

if [[ "${NB_KO}" -ge "${WARN}" ]]; then
    echo "WARNING - ${NB_KO}/${NB_TOTAL} port(s) du cluster injoignable(s) : ${LISTE_KO} | ${PERFDATA}"
    exit $WARNING
fi

# Le lien fonctionne encore, mais la règle a disparu : rupture imminente
if [[ "${REGLE_PRESENTE}" -eq 0 ]]; then
    echo "WARNING - Les ${NB_OK} ports répondent, mais la règle autorisant ${RESEAU} a disparu du pare-feu : le cluster tombera au prochain rechargement | ${PERFDATA}"
    exit $WARNING
fi

echo "OK - Cluster opérationnel : ${NB_OK}/${NB_TOTAL} ports joignables sur le lien dédié$([[ "${FILTRAGE_ACTIF}" -eq 1 ]] && echo ", règle ${RESEAU} présente") | ${PERFDATA}"
exit $OK
