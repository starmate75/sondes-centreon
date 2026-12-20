#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : renouveler_jeton_sewan.sh
# Description : Obtient et renouvelle le jeton d'accès à l'API GraphQL Sewan.
#               Le compte d'API est un client Keycloak : le jeton s'obtient en
#               client_credentials, vit 12 h et n'est accompagné d'aucun
#               refresh token, il faut donc en redemander un complet. Le jeton
#               est déposé dans un fichier que sewan_credentials.conf relit :
#               les sondes n'interrogent jamais Keycloak elles-mêmes.
#               Le renouvellement n'a lieu que sous la marge : lancé toutes les
#               30 min avec la marge par défaut de 6 h, un incident Keycloak
#               laisse douze tentatives avant l'expiration du jeton en place.
# Date        : 2026-09-10
# Version     : 1.1
# Usage       : ./renouveler_jeton_sewan.sh [-C <conf>] [-d <rep>] [-r <minutes>] [-f] [-t <secondes>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Premier dépôt du jeton à l'installation. Toujours en centreon-engine : lancé
#   en root, le répertoire et le jeton appartiendraient à root, le cron ne
#   pourrait plus les remplacer et les sondes ne pourraient plus les lire.
#   sudo -u centreon-engine /usr/lib/centreon/plugins/renouveler_jeton_sewan.sh -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan
#
#   Renouvellement immédiat, quelle que soit la durée restante :
#   sudo -u centreon-engine /usr/lib/centreon/plugins/renouveler_jeton_sewan.sh -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan -f
#
#   --- Planification : crontab de centreon-engine, éditée depuis root ---
#   crontab -u centreon-engine -e
#   */30 * * * * /usr/lib/centreon/plugins/renouveler_jeton_sewan.sh -C /etc/centreon/sewan_credentials.conf -d /var/lib/centreon/sewan 2>&1 | logger -t renouveler_jeton_sewan
#
# CODES RETOUR :
#   0  jeton valide (renouvelé, ou encore au-delà de la marge)
#   1  renouvellement échoué, le jeton en place reste valide
#   2  renouvellement échoué, plus aucun jeton valide
#   3  configuration inexploitable
# =============================================================================

set -uo pipefail
IFS=$'\n\t'
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly URL_JETON_DEFAUT="https://authcloudservice.com/auth/realms/foundation-eu-west-1-production/protocol/openid-connect/token"
readonly MARGE_DEFAUT=360
readonly TIMEOUT_DEFAUT=20
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# Affiche l'aide et quitte
afficher_aide() {
    echo "Usage : $(basename "$0") [-C <conf>] [-d <rep>] [-r <minutes>] [-f] [-t <secondes>]"
    echo ""
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire de dépôt du jeton (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -r  Marge en minutes : renouvellement si le jeton expire avant (défaut: ${MARGE_DEFAUT})"
    echo "  -f  Renouveler sans tenir compte de la durée restante"
    echo "  -t  Timeout de la requête Keycloak en secondes (défaut: ${TIMEOUT_DEFAUT})"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Sortie : <rep>/jeton et <rep>/jeton.expiration (epoch)"
    exit $STATE_OK
}

# Traduit un code retour curl en message lisible
traduire_erreur_curl() {
    local code=$1
    case $code in
        6)  echo "résolution DNS impossible" ;;
        7)  echo "connexion impossible (flux sortant filtré ou service indisponible)" ;;
        28) echo "timeout, aucune réponse dans le délai imparti" ;;
        35) echo "échec de négociation SSL/TLS" ;;
        52) echo "réponse vide du serveur" ;;
        56) echo "réception réseau échouée (connexion coupée en transfert)" ;;
        60) echo "certificat serveur non vérifiable" ;;
        *)  echo "erreur curl non répertoriée (voir man curl, EXIT CODES)" ;;
    esac
}

# Convertit un epoch en date lisible
date_lisible() {
    date -d "@$1" '+%d/%m/%Y %H:%M'
}

# Quitte sur un échec de renouvellement, en distinguant un jeton encore utilisable d'un accès perdu
echec_renouvellement() {
    local motif="$1"
    if (( expiration_actuelle > $(date +%s) )); then
        echo "WARNING - Renouvellement du jeton Sewan échoué : ${motif} — le jeton en place reste valide jusqu'au $(date_lisible "$expiration_actuelle")"
        exit $STATE_WARNING
    fi
    echo "CRITICAL - Renouvellement du jeton Sewan échoué : ${motif} — aucun jeton valide, toutes les sondes Sewan sortiront en UNKNOWN"
    exit $STATE_CRITICAL
}

fichier_conf="$CONF_DEFAUT"
rep_cache="$REP_CACHE_DEFAUT"
marge_min="$MARGE_DEFAUT"
timeout_api="$TIMEOUT_DEFAUT"
force=0

while getopts ":C:d:r:ft:h" opt; do
    case $opt in
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        r) marge_min="$OPTARG" ;;
        f) force=1 ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        :) echo "UNKNOWN - Valeur manquante pour l'option -${OPTARG}"; exit $STATE_UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

for reglage in marge_min timeout_api; do
    [[ "${!reglage}" =~ ^[0-9]+$ ]] && continue
    echo "UNKNOWN - Réglage invalide : ${reglage}=${!reglage}"
    exit $STATE_UNKNOWN
done

for commande in curl jq flock; do
    command -v "$commande" &>/dev/null && continue
    echo "UNKNOWN - la commande ${commande} est requise mais absente"
    exit $STATE_UNKNOWN
done

if [[ ! -r "$fichier_conf" ]]; then
    echo "UNKNOWN - Fichier de credentials illisible : ${fichier_conf}"
    exit $STATE_UNKNOWN
fi
# shellcheck source=/dev/null
source "$fichier_conf" 2>/dev/null || {
    echo "UNKNOWN - Fichier de credentials non exploitable : ${fichier_conf}"
    exit $STATE_UNKNOWN
}
if [[ -z "${SEWAN_IDENTIFIANT:-}" || -z "${SEWAN_MOT_DE_PASSE:-}" ]]; then
    echo "UNKNOWN - SEWAN_IDENTIFIANT ou SEWAN_MOT_DE_PASSE absent de ${fichier_conf}"
    exit $STATE_UNKNOWN
fi
url_jeton="${SEWAN_URL_JETON:-$URL_JETON_DEFAUT}"

if ! mkdir -p "$rep_cache" 2>/dev/null || [[ ! -w "$rep_cache" ]]; then
    echo "UNKNOWN - Répertoire de dépôt inaccessible en écriture : ${rep_cache}"
    exit $STATE_UNKNOWN
fi
fichier_jeton="${rep_cache}/jeton"
fichier_expiration="${rep_cache}/jeton.expiration"

# Une exécution concurrente a pu renouveler pendant l'attente du verrou :
# l'état du jeton n'est donc lu qu'une fois le verrou obtenu.
exec 9>"${rep_cache}/.jeton.verrou"
if ! flock -w $(( timeout_api + 10 )) 9; then
    echo "UNKNOWN - Verrou ${rep_cache}/.jeton.verrou non obtenu, une autre exécution est bloquée"
    exit $STATE_UNKNOWN
fi

expiration_actuelle=0
if [[ -s "$fichier_jeton" && -r "$fichier_expiration" ]]; then
    expiration_actuelle=$(< "$fichier_expiration")
    [[ "$expiration_actuelle" =~ ^[0-9]+$ ]] || expiration_actuelle=0
fi

maintenant=$(date +%s)
if (( force == 0 && expiration_actuelle - maintenant > marge_min * 60 )); then
    echo "OK - Jeton Sewan valide jusqu'au $(date_lisible "$expiration_actuelle"), pas de renouvellement"
    exit $STATE_OK
fi

tmp_jeton=""
tmp_expiration=""
trap 'rm -f "$tmp_jeton" "$tmp_expiration"' EXIT

# Secret passé sur l'entrée standard pour qu'il n'apparaisse pas dans ps, et par
# printf : un <<< ajouterait un saut de ligne que Keycloak refuse comme secret invalide.
reponse=$(printf '%s' "$SEWAN_MOT_DE_PASSE" | curl -s --max-time "$timeout_api" --connect-timeout 5 \
    -w '\n%{http_code}' \
    -X POST "$url_jeton" \
    --data-urlencode "grant_type=client_credentials" \
    --data-urlencode "client_id=${SEWAN_IDENTIFIANT}" \
    --data-urlencode "client_secret@-" 2>/dev/null)
code_curl=$?

if (( code_curl != 0 )); then
    echec_renouvellement "Keycloak injoignable (curl exit ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
fi

code_http="${reponse##*$'\n'}"
corps="${reponse%$'\n'*}"

if [[ "$code_http" != "200" ]]; then
    detail=$(jq -r '[.error, .error_description] | map(select(. != null)) | join(" : ")' <<< "$corps" 2>/dev/null) || true
    echec_renouvellement "HTTP ${code_http}${detail:+ (${detail})}"
fi

jeton=$(jq -r '.access_token // empty' <<< "$corps" 2>/dev/null) || true
duree=$(jq -r '.expires_in // empty' <<< "$corps" 2>/dev/null) || true

if [[ ! "$jeton" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echec_renouvellement "réponse Keycloak sans access_token exploitable"
fi
if [[ ! "$duree" =~ ^[0-9]+$ ]] || (( duree == 0 )); then
    echec_renouvellement "réponse Keycloak sans durée de validité (expires_in)"
fi

# Expiration calculée depuis l'envoi de la requête, pas depuis sa réception :
# le jeton ne doit jamais être cru valide plus longtemps qu'il ne l'est.
expiration=$(( maintenant + duree ))

if ! { tmp_jeton=$(mktemp "${rep_cache}/.jeton.XXXXXX") \
        && tmp_expiration=$(mktemp "${rep_cache}/.jeton.expiration.XXXXXX") \
        && printf '%s' "$jeton" > "$tmp_jeton" \
        && printf '%s\n' "$expiration" > "$tmp_expiration" \
        && chmod 600 "$tmp_jeton" "$tmp_expiration" \
        && mv -f "$tmp_jeton" "$fichier_jeton" \
        && mv -f "$tmp_expiration" "$fichier_expiration"; } 2>/dev/null; then
    echec_renouvellement "écriture impossible dans ${rep_cache}"
fi

echo "OK - Jeton Sewan renouvelé, valide jusqu'au $(date_lisible "$expiration") ($(( duree / 60 )) min)"
exit $STATE_OK
