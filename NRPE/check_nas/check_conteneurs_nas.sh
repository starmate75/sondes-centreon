#!/usr/bin/env bash
# =============================================================================
# NOM         : check_conteneurs_nas.sh
# DESCRIPTION : Vérifie que les conteneurs Docker attendus tournent sur un NAS
#               Synology, dont le socket Docker n'est pas exposé au réseau
# USAGE       : check_conteneurs_nas.sh -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>]
#               -l <liste_attendue> [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.2
# MODIF       : 1.2 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Les sondes Docker classiques passent par l'API REST du démon, que DSM
#   n'expose pas au réseau. Les conteneurs d'un NAS Synology échappent donc à
#   la supervision alors qu'ils portent des services critiques.
#
#   Certains conteneurs sont des dépendances silencieuses : si la base ou le
#   cache d'Authentik s'arrête, c'est TOUT l'accès externe qui tombe — Centreon,
#   Sonarr, Radarr — sans qu'aucune sonde applicative ne désigne la cause.
#
#   La sonde compare la liste des conteneurs en cours d'exécution à une liste
#   attendue : un conteneur manquant ou arrêté est signalé nommément.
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
#   Le mot-clé « conteneurs » renvoie une ligne <nom>=<etat> par conteneur.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Pile Authentik et VPN :
#   ./check_conteneurs_nas.sh -N 192.0.2.198 \
#     -l authentik-server,authentik-worker,authentik-postgresql,authentik-redis,gluetun,transmission
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_conteneurs_nas.sh -N $HOSTADDRESS$ -l $_SERVICECONTENEURS$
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
ATTENDUS=""

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> [-u <user_ssh>] [-S <port_ssh>] -l <liste_attendue> [-h]"
    echo ""
    echo "Options:"
    echo "  -N  Hôte hébergeant les conteneurs (obligatoire)"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -l  Conteneurs attendus, séparés par des virgules (obligatoire)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:u:S:l:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        l) ATTENDUS="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

[[ -z "${NAS}"      ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }
[[ -z "${ATTENDUS}" ]] && { echo "UNKNOWN - Liste des conteneurs attendus manquante (-l)"; exit $UNKNOWN; }

ETAT=$(timeout 45 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" conteneurs 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (clé SSH verrouillée absente ?)"; exit $UNKNOWN; }

MANQUANTS=""
ARRETES=""
NB_OK=0
NB_ATTENDUS=0

IFS=',' read -ra LISTE <<< "${ATTENDUS}"
for conteneur in "${LISTE[@]}"; do
    conteneur=$(echo "${conteneur}" | tr -d ' ')
    [[ -z "${conteneur}" ]] && continue
    NB_ATTENDUS=$(( NB_ATTENDUS + 1 ))
    ligne=$(echo "${ETAT}" | grep "^${conteneur}=")
    if [[ -z "${ligne}" ]]; then
        MANQUANTS="${MANQUANTS}${conteneur} "
    elif [[ "${ligne#*=}" == "running" ]]; then
        NB_OK=$(( NB_OK + 1 ))
    else
        ARRETES="${ARRETES}${conteneur}(${ligne#*=}) "
    fi
done

NB_TOTAL=$(echo "${ETAT}" | grep -c '=')
PERFDATA="'conteneurs_attendus'=${NB_ATTENDUS} 'conteneurs_actifs'=${NB_OK} 'conteneurs_absents'=$(( NB_ATTENDUS - NB_OK )) 'conteneurs_total'=${NB_TOTAL}"

if [[ -n "${MANQUANTS}" ]] || [[ -n "${ARRETES}" ]]; then
    SORTIE="CRITICAL - ${NB_OK}/${NB_ATTENDUS} conteneur(s) en fonctionnement"
    [[ -n "${ARRETES}"   ]] && SORTIE="${SORTIE} - arrêté(s) : ${ARRETES% }"
    [[ -n "${MANQUANTS}" ]] && SORTIE="${SORTIE} - absent(s) : ${MANQUANTS% }"
    echo "$(echo "${SORTIE}" | cut -c1-300) | ${PERFDATA}"
    exit $CRITICAL
fi

echo "OK - ${NB_OK}/${NB_ATTENDUS} conteneur(s) attendu(s) en fonctionnement, ${NB_TOTAL} présent(s) sur l'hôte | ${PERFDATA}"
exit $OK
