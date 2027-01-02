#!/usr/bin/env bash
# =============================================================================
# NOM         : check_version_amont.sh
# DESCRIPTION : Compare la version d'un conteneur en service à la dernière
#               version publiée en amont sur GitHub, et signale ce qu'un tag
#               épinglé ne rattrapera jamais
# USAGE       : check_version_amont.sh -N <hote_nas> -C <conteneur> -d <depot>
#               [-b <branche_epinglee>] [-s <warning|critical>] [-u <user_ssh>]
#               [-S <port_ssh>] [-t <timeout>] [-h]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.3
# MODIF       : 1.3 : nom du programme lu sans processus
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Deux briques ne peuvent pas suivre l'amont automatiquement :
#
#   • gluetun est épinglé sur « v3 » parce que son « latest » est une build de
#     la branche master, pas une release. Le tag rattrape les correctifs 3.x
#     mais ignorera une v4 pour toujours.
#   • Authentik est exclu des mises à jour automatiques : ses migrations de
#     schéma doivent être appliquées de façon supervisée.
#
#   Dans les deux cas l'épinglage est justifié, mais il crée un angle mort : la
#   version amont peut avancer des mois sans que rien ne le signale. Cette sonde
#   supprime l'angle mort sans forcer la mise à jour — c'est l'humain qui décide
#   quand basculer, et il sait qu'il y a quelque chose à décider.
#
#   La version comparée est lue dans le label OCI du conteneur, pas dans le tag
#   de l'image : un tag flottant comme « v3 » ne dit pas sur quelle version on
#   tourne réellement.
# =============================================================================
# CONFIGURATION :
#
#   Accès en lecture via une clé SSH VERROUILLÉE sur le collecteur (mot-clé
#   « versions », collecteur 1.4 ou supérieur), et accès sortant du poller vers
#   api.github.com.
#
#   L'option -b déclare la branche sur laquelle la brique est épinglée. Une
#   version amont hors de cette branche est un changement majeur : elle ne sera
#   jamais récupérée par le tag et exige une bascule manuelle.
#
#   L'option -s règle la sévérité de l'écart. Elle vaut « warning » par défaut,
#   mais Authentik justifie « critical » : c'est la passerelle entre le WAN et
#   le LAN, elle n'est pas mise à jour automatiquement, et un correctif de
#   sécurité qui attend là n'est pas un simple retard de version.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   gluetun, épinglé sur la branche 3 :
#   ./check_version_amont.sh -N 192.0.2.198 -C gluetun -d passteque/gluetun -b 3
#
#   Authentik : toute version disponible est critique (aucune branche épinglée,
#   la mise à jour est manuelle et porte les correctifs de sécurité) :
#   ./check_version_amont.sh -N 192.0.2.198 -C authentik-server -d goauthentik/authentik -s critical
#
#   Sans branche : tout écart avec l'amont est signalé
#   ./check_version_amont.sh -N 192.0.2.198 -C gluetun -d passteque/gluetun
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_version_amont.sh -N $HOSTADDRESS$ -C $_SERVICECONTENEUR$ -d $_SERVICEDEPOT$ -b $_SERVICEBRANCHE$ -s $_SERVICESEVERITE$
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
CONTENEUR=""
DEPOT=""
BRANCHE=""
SEVERITE="warning"
USER_SSH="supervision"
PORT_SSH=22
TIMEOUT=15

usage() {
    echo "Usage: ${PROGNAME} -N <hote_nas> -C <conteneur> -d <depot_github>"
    echo "       [-b <branche_epinglee>] [-s <warning|critical>] [-u <user_ssh>] [-S <port_ssh>] [-t <timeout>] [-h]"
    echo ""
    echo "Options:"
    echo "  -N  Hôte hébergeant le conteneur (obligatoire)"
    echo "  -C  Nom du conteneur (obligatoire)"
    echo "  -d  Dépôt GitHub amont, format proprietaire/depot (obligatoire)"
    echo "  -b  Branche sur laquelle la brique est épinglée (ex: 3, 2026.5)"
    echo "  -s  Sévérité si une version est disponible : warning ou critical (défaut: ${SEVERITE})"
    echo "  -u  Utilisateur SSH (défaut: ${USER_SSH})"
    echo "  -S  Port SSH (défaut: ${PORT_SSH})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

while getopts "N:C:d:b:s:u:S:t:h" opt; do
    case "${opt}" in
        N) NAS="${OPTARG}" ;;
        C) CONTENEUR="${OPTARG}" ;;
        d) DEPOT="${OPTARG}" ;;
        b) BRANCHE="${OPTARG}" ;;
        s) SEVERITE="${OPTARG}" ;;
        u) USER_SSH="${OPTARG}" ;;
        S) PORT_SSH="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if ! command -v curl &>/dev/null; then
    echo "UNKNOWN - Commande 'curl' introuvable"
    exit $UNKNOWN
fi

[[ -z "${NAS}"       ]] && { echo "UNKNOWN - Hôte manquant (-N)"; exit $UNKNOWN; }
[[ -z "${CONTENEUR}" ]] && { echo "UNKNOWN - Conteneur manquant (-C)"; exit $UNKNOWN; }
[[ -z "${DEPOT}"     ]] && { echo "UNKNOWN - Dépôt GitHub manquant (-d)"; exit $UNKNOWN; }

# Une macro Centreon laissée vide ne disparaît pas de la ligne de commande :
# « -b » avalerait l'option suivante comme argument. La valeur « aucune »
# déclare explicitement qu'aucune branche n'est épinglée.
[[ "${BRANCHE}" == "aucune" ]] && BRANCHE=""

case "${SEVERITE}" in
    warning)  readonly CODE_ECART=$WARNING;  readonly LIBELLE_ECART="WARNING"  ;;
    critical) readonly CODE_ECART=$CRITICAL; readonly LIBELLE_ECART="CRITICAL" ;;
    *) echo "UNKNOWN - Sévérité invalide (-s warning|critical)"; exit $UNKNOWN ;;
esac

# Normalise une référence de version en un numéro comparable : les projets
# préfixent diversement (refs/tags/version/2026.5.6, v3.41.3, version/2026.5.6)
normaliser() {
    printf '%s' "$1" \
        | sed -e 's|^refs/tags/||' -e 's|^version/||' -e 's|^release-||' -e 's|^v||'
}

ETAT=$(timeout 25 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${PORT_SSH}" "${USER_SSH}@${NAS}" versions 2>/dev/null)

[[ -z "${ETAT}" ]] && { echo "UNKNOWN - Collecteur injoignable sur ${NAS} (clé SSH verrouillée absente ?)"; exit $UNKNOWN; }

BRUTE=$(printf '%s\n' "${ETAT}" | grep -m1 "^${CONTENEUR}=" | cut -d= -f2-)

if [[ -z "${BRUTE}" ]]; then
    echo "UNKNOWN - Conteneur ${CONTENEUR} absent des conteneurs en service sur ${NAS}"
    exit $UNKNOWN
fi

if [[ "${BRUTE}" == "-" ]]; then
    echo "UNKNOWN - ${CONTENEUR} ne publie pas de label de version (org.opencontainers.image.version)"
    exit $UNKNOWN
fi

LOCALE=$(normaliser "${BRUTE}")

# Une build de branche de développement ne porte pas de numéro : la comparer à
# une release n'a pas de sens, et c'est en soi ce qu'il faut signaler.
if [[ ! "${LOCALE}" =~ ^[0-9] ]]; then
    echo "WARNING - ${CONTENEUR} tourne sur « ${BRUTE} », pas sur une version publiée — comparaison impossible"
    exit $WARNING
fi

REPONSE=$(curl -sS -m "${TIMEOUT}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/${DEPOT}/releases/latest" 2>/dev/null)

AMONT_BRUTE=$(printf '%s' "${REPONSE}" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)

if [[ -z "${AMONT_BRUTE}" ]]; then
    # Certains projets ne marquent aucune release « latest » : on retombe sur la
    # plus récente de la liste plutôt que de rendre la sonde inutilisable.
    REPONSE=$(curl -sS -m "${TIMEOUT}" -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${DEPOT}/releases?per_page=1" 2>/dev/null)
    AMONT_BRUTE=$(printf '%s' "${REPONSE}" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi

[[ -z "${AMONT_BRUTE}" ]] && { echo "UNKNOWN - Aucune release lisible pour ${DEPOT} (API GitHub injoignable ou dépôt sans release)"; exit $UNKNOWN; }

AMONT=$(normaliser "${AMONT_BRUTE}")

# 1 si la version amont est bien à jour vis-à-vis du local, 0 sinon
A_JOUR=0
[[ "${LOCALE}" == "${AMONT}" ]] && A_JOUR=1

PERFDATA="'a_jour'=${A_JOUR};;;0;1"

if [[ "${A_JOUR}" -eq 1 ]]; then
    echo "OK - ${CONTENEUR} en ${LOCALE}, dernière version publiée par ${DEPOT} | ${PERFDATA}"
    exit $OK
fi

# Hors de la branche épinglée : aucun tag ne rattrapera cet écart, il faut une
# bascule décidée. C'est le cas que la sonde existe pour attraper.
if [[ -n "${BRANCHE}" ]] && [[ "${AMONT}" != "${BRANCHE}"* ]]; then
    echo "${LIBELLE_ECART} - ${CONTENEUR} : ${AMONT} disponible hors de la branche épinglée ${BRANCHE} (en service : ${LOCALE}) — bascule manuelle nécessaire | ${PERFDATA}"
    exit $CODE_ECART
fi

echo "${LIBELLE_ECART} - ${CONTENEUR} en ${LOCALE}, ${AMONT} disponible en amont | ${PERFDATA}"
exit $CODE_ECART
