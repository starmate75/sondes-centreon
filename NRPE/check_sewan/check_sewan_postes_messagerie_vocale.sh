#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_postes_messagerie_vocale.sh
# Description : Configuration des messageries vocales du parc Sewan, lue dans
#               l'instantané du collecteur lancé en mode étendu (-A). Traque
#               les configurations qui perdent des messages sans rien casser :
#               notification par courriel activée mais adresse absente, et
#               comptes actifs sans messagerie du tout. Aucun appel API.
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_sewan_postes_messagerie_vocale.sh [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-S] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   État des messageries vocales de l'organisation par défaut :
#   ./check_sewan_postes_messagerie_vocale.sh
#
#   Signaler aussi les comptes actifs sans messagerie activée :
#   ./check_sewan_postes_messagerie_vocale.sh -S -w 5 -c 20
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Nécessite collecte_sewan_endpoints.sh -A dans la crontab.
#   Commande Centreon :
#   $USER1$/check_sewan_postes_messagerie_vocale.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly SEUIL_W_DEFAUT=1
readonly SEUIL_C_DEFAUT=10

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-S] [-F <min>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Nombre de configurations en anomalie -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Nombre de configurations en anomalie -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -S  Compter aussi les comptes actifs sans messagerie activée"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune configuration incohérente"
    echo "  1 = WARNING  Configurations en anomalie au-dessus du seuil -w"
    echo "  2 = CRITICAL Configurations en anomalie au-dessus du seuil -c"
    echo "  3 = UNKNOWN  Instantané absent, périmé, ou collecté sans le mode étendu"
    exit 0
}

fichier_conf="$CONF_DEFAUT"
organisation=""
rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
compter_sans_messagerie=0

while getopts "o:C:d:w:c:F:Sh" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        S) compter_sans_messagerie=1 ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

# L'organisation peut venir du fichier de credentials plutôt que de la ligne de commande
if [[ -z "$organisation" && -r "$fichier_conf" ]]; then
    # shellcheck source=/dev/null
    source "$fichier_conf" 2>/dev/null
    organisation="${SEWAN_ORGANISATION_ID:-}"
fi
if [[ -z "$organisation" ]]; then
    echo "UNKNOWN - Organisation Sewan non précisée (-o ou SEWAN_ORGANISATION_ID)"
    exit $STATE_UNKNOWN
fi

fichier_cache="${rep_cache}/${organisation}.json"
if [[ ! -r "$fichier_cache" ]]; then
    echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_endpoints.sh -o ${organisation}"
    exit $STATE_UNKNOWN
fi
if ! jq -e '.collecte.epoch' "$fichier_cache" &>/dev/null; then
    echo "UNKNOWN - Instantané illisible ou incomplet : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi

epoch_collecte=$(jq -r '.collecte.epoch' "$fichier_cache")
age_min=$(( ( $(date +%s) - epoch_collecte ) / 60 ))
if (( age_min > fraicheur_max )); then
    echo "UNKNOWN - Instantané périmé : ${age_min} min (max ${fraicheur_max}) — le collecteur ne tourne plus ?"
    exit $STATE_UNKNOWN
fi

etendue=$(jq -r '.collecte.etendue // false' "$fichier_cache")
if [[ "$etendue" != "true" ]]; then
    echo "UNKNOWN - Instantané collecté sans le mode étendu — relancer collecte_sewan_endpoints.sh -A"
    exit $STATE_UNKNOWN
fi

lignes=$(jq -r '
    .comptes[]
    | select(.isActive != false)
    | select(.detail.messagerie != null)
    | [ (.voipLogin // .id),
        (.siteName // "site inconnu"),
        (if .detail.messagerie.isVoicemailEnabled then "1" else "0" end),
        (if .detail.messagerie.isEmailNotificationsEnabled then "1" else "0" end),
        (.detail.messagerie.emailVoicemailAddress // "") ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)

nb_examines=0; nb_activees=0; nb_sans=0; nb_notif=0; nb_incoherentes=0
detail=""; nb_aff=0

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r login site activee notif adresse; do
    [[ -z "$login" ]] && continue
    (( nb_examines++ ))
    if [[ "$activee" != "1" ]]; then
        (( nb_sans++ ))
        if (( compter_sans_messagerie == 1 )); then
            (( nb_aff < MAX_DETAIL )) && { detail+="${login}@${site} sans messagerie / "; (( nb_aff++ )); }
        fi
        continue
    fi
    (( nb_activees++ ))
    [[ "$notif" == "1" ]] && (( nb_notif++ ))
    # Notification par courriel demandée mais sans destinataire : le message est
    # déposé et personne n'est prévenu.
    if [[ "$notif" == "1" && -z "$adresse" ]]; then
        (( nb_incoherentes++ ))
        (( nb_aff < MAX_DETAIL )) && { detail+="${login}@${site} notif sans adresse / "; (( nb_aff++ )); }
    fi
done <<< "$lignes"

if (( nb_examines == 0 )); then
    echo "UNKNOWN - Aucune configuration de messagerie dans l'instantané"
    exit $STATE_UNKNOWN
fi

nb_anomalies="$nb_incoherentes"
(( compter_sans_messagerie == 1 )) && nb_anomalies=$(( nb_incoherentes + nb_sans ))
(( nb_anomalies > nb_aff )) && detail+="(+$(( nb_anomalies - nb_aff )) autres) / "

perf="'comptes_examines'=${nb_examines};;;0 'messageries_actives'=${nb_activees};;;0 'sans_messagerie'=${nb_sans};;;0 'notifications_email'=${nb_notif};;;0 'configurations_incoherentes'=${nb_incoherentes};${seuil_warning};${seuil_critical};0"

if (( nb_anomalies >= seuil_critical )); then
    echo "CRITICAL - ${nb_anomalies} configuration(s) de messagerie en anomalie sur ${nb_examines} -> ${detail% / } | ${perf}"
    exit $STATE_CRITICAL
elif (( nb_anomalies >= seuil_warning )); then
    echo "WARNING - ${nb_anomalies} configuration(s) de messagerie en anomalie sur ${nb_examines} -> ${detail% / } | ${perf}"
    exit $STATE_WARNING
else
    echo "OK - ${nb_activees}/${nb_examines} messagerie(s) vocale(s) active(s), ${nb_notif} avec notification courriel | ${perf}"
    exit $STATE_OK
fi
