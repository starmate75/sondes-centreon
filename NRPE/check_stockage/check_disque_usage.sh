#!/usr/bin/env bash
# =============================================================================
# NOM         : check_disque_usage.sh
# DESCRIPTION : Vérifie l'utilisation des partitions disque en pourcentage
# USAGE       : check_disque_usage.sh [-m <mounts>] [-x <exclude>] [-w <warn>] [-c <crit>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de toutes les partitions :
#   ./check_disque_usage.sh
#
#   Partitions spécifiques avec seuils :
#   ./check_disque_usage.sh -m /,/var,/home -w 80 -c 90
#
#   Avec exclusion de types FS :
#   ./check_disque_usage.sh -x tmpfs,devtmpfs,squashfs
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_disque_usage.sh -m $_SERVICEMOUNTS$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_disque_usage]=/usr/lib/nagios/plugins/check_disque_usage.sh -m $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_disque_usage -a $_SERVICEMOUNTS$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_disque_usage : /usr/lib/nagios/plugins/check_disque_usage.sh -m $ARG1$ -w $ARG2$ -c $ARG3$
#   Commande Centreon :
#   check_disque_usage!$_SERVICEMOUNTS$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Codes retour Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
WARN=80
CRIT=90
TIMEOUT=10
MOUNTS=""
EXCLUDE="tmpfs,devtmpfs,squashfs"

# --- Affichage de l'aide ---
usage() {
    echo "Usage: $(basename "$0") [-m <mounts>] [-x <exclude>] [-w <warn>] [-c <crit>] [-t <timeout>]"
    echo "  -m  Points de montage à surveiller, séparés par virgule (ex: /,/var,/home)"
    echo "  -x  Types de FS à exclure, séparés par virgule (défaut: ${EXCLUDE})"
    echo "  -w  Seuil warning en %  (défaut: ${WARN})"
    echo "  -c  Seuil critical en % (défaut: ${CRIT})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    exit "${UNKNOWN}"
}

# --- Parsing des options ---
while getopts "m:x:w:c:t:h" opt; do
    case "${opt}" in
        m) MOUNTS="${OPTARG}" ;;
        x) EXCLUDE="${OPTARG}" ;;
        w) WARN="${OPTARG}" ;;
        c) CRIT="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) usage ;;
    esac
done

# --- Récupération des données df ---
df_output=$(timeout "${TIMEOUT}" df -P 2>/dev/null)
if [[ $? -ne 0 || -z "${df_output}" ]]; then
    echo "UNKNOWN - Échec de la commande df -P"
    exit "${UNKNOWN}"
fi

# --- Construction de la liste des FS exclus (pour awk) ---
# Transformation "tmpfs,devtmpfs,squashfs" → regex "tmpfs|devtmpfs|squashfs"
exclude_regex=$(echo "${EXCLUDE}" | tr ',' '|')

# --- Traitement des partitions ---
statut_global="${OK}"
msg_critique=""
msg_warning=""
msg_ok=""
perfdata=""

# Fonction pour convertir un nom de montage en label perfdata valide
label_propre() {
    local point="$1"
    # Remplace / par _ et supprime les caractères problématiques
    echo "${point}" | sed "s|/|_|g; s|^_||; s|[^a-zA-Z0-9_]|_|g"
    # Cas racine : retourner "root" si vide
}

# Parcours de la liste des partitions
while read -r fs taille utilise dispo pct montage; do
    # Ignorer l'en-tête
    [[ "${fs}" == "Filesystem" ]] && continue

    # Vérification du type de FS à exclure (basé sur le nom du FS)
    if echo "${fs}" | grep -qE "(${exclude_regex})"; then
        continue
    fi

    # Si -m est spécifié, filtrer uniquement les points de montage demandés
    if [[ -n "${MOUNTS}" ]]; then
        mount_match=0
        # Parcours de la liste des montages demandés
        IFS=',' read -ra liste_mounts <<< "${MOUNTS}"
        for m in "${liste_mounts[@]}"; do
            if [[ "${montage}" == "${m}" ]]; then
                mount_match=1
                break
            fi
        done
        [[ "${mount_match}" -eq 0 ]] && continue
    fi

    # Extraction du pourcentage (suppression du %)
    usage_pct="${pct//%/}"

    # Vérification que c'est bien un nombre
    if ! [[ "${usage_pct}" =~ ^[0-9]+$ ]]; then
        continue
    fi

    # Construction du label perfdata
    if [[ "${montage}" == "/" ]]; then
        label="root"
    else
        label=$(label_propre "${montage}")
    fi

    # Ajout à la perfdata
    perfdata="${perfdata} 'usage_${label}'=${usage_pct}%;${WARN};${CRIT};0;100"

    # Évaluation du seuil
    if [[ "${usage_pct}" -ge "${CRIT}" ]]; then
        msg_critique="${msg_critique} ${montage}:${usage_pct}%"
        [[ "${statut_global}" -lt "${CRITICAL}" ]] && statut_global="${CRITICAL}"
    elif [[ "${usage_pct}" -ge "${WARN}" ]]; then
        msg_warning="${msg_warning} ${montage}:${usage_pct}%"
        [[ "${statut_global}" -lt "${WARNING}" ]] && statut_global="${WARNING}"
    else
        msg_ok="${msg_ok} ${montage}:${usage_pct}%"
    fi

done <<< "${df_output}"

# --- Vérification qu'on a bien des données ---
if [[ -z "${perfdata}" ]]; then
    echo "UNKNOWN - Aucune partition à surveiller trouvée"
    exit "${UNKNOWN}"
fi

# --- Construction du message final ---
case "${statut_global}" in
    "${CRITICAL}")
        message="CRITICAL - Partitions critiques:${msg_critique}"
        [[ -n "${msg_warning}" ]] && message="${message} | Warning:${msg_warning}"
        [[ -n "${msg_ok}" ]]      && message="${message} | OK:${msg_ok}"
        ;;
    "${WARNING}")
        message="WARNING - Partitions en warning:${msg_warning}"
        [[ -n "${msg_ok}" ]]      && message="${message} | OK:${msg_ok}"
        ;;
    *)
        message="OK - Toutes les partitions sont dans les seuils:${msg_ok}"
        ;;
esac

echo "${message} |${perfdata}"
exit "${statut_global}"
