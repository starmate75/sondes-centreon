#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_paperless.sh
# Description : Santé de Paperless-ngx par son API REST :
#                 - /api/status/ : base de données, Redis, Celery → CRITICAL ;
#                   index de recherche, classifieur, contrôle de cohérence →
#                   WARNING ;
#                 - imports en échec non acquittés (/api/tasks/, status
#                   failure) dont le document est ABSENT de Paperless →
#                   WARNING, nom des fichiers dans la sortie. Ignorés : les
#                   doublons (result_data.duplicate_of) et les échecs dont le
#                   fichier a été réimporté depuis (même nom d'origine) ;
#                 - tâches « started » non acquittées depuis plus de -s min →
#                   WARNING (file d'ingestion bloquée).
#               Un échec d'import est un document absent de Paperless : sans
#               cette sonde, il reste invisible (vécu en octobre 2026 : 15
#               documents restés des semaines dans le dossier scratch).
#               Acquitter un échec dans l'interface (Tâches) éteint l'alerte.
# Date        : 2026-12-23
# Version     : 1.4
# Usage       : ./check_paperless.sh [-f <fichier_conf>] [-s <minutes>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification complète :
#   ./check_paperless.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Fichier /etc/centreon/paperless_credentials.conf : PAPERLESS_URL, PAPERLESS_TOKEN
#   Commande Centreon :
#   $USER1$/check_paperless.sh
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-f <fichier_conf>] [-s <minutes>] [-t <timeout>]"
    echo ""
    echo "  -f  Fichier de configuration (défaut: /etc/centreon/paperless_credentials.conf)"
    echo "      Variables : PAPERLESS_URL (ex. http://10.172.120.198:8000), PAPERLESS_TOKEN"
    echo "  -s  Âge d'une tâche en cours au-delà duquel elle est jugée bloquée, en minutes (défaut: 60)"
    echo "  -t  Timeout des appels API en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Paperless sain, aucun import en échec ni bloqué"
    echo "  1 = WARNING  Import en échec non acquitté, tâche bloquée, index/classifieur/contrôle en erreur"
    echo "  2 = CRITICAL Base de données, Redis ou Celery en erreur"
    echo "  3 = UNKNOWN  API injoignable, jeton refusé, configuration absente"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
fichier_conf="/etc/centreon/paperless_credentials.conf"
age_bloquee=60
timeout_api=20

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "f:s:t:h" opt; do
    case $opt in
        f) fichier_conf="$OPTARG" ;;
        s) age_bloquee="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérifications ──────────────────────────────────────────────────────────
[[ "$age_bloquee" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur -s non entière"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise mais absente"; exit $UNKNOWN; }
[[ -r "$fichier_conf" ]] || { echo "UNKNOWN - Fichier de configuration illisible : $fichier_conf"; exit $UNKNOWN; }
source "$fichier_conf"
[[ -z "${PAPERLESS_URL:-}" || -z "${PAPERLESS_TOKEN:-}" ]] && { echo "UNKNOWN - PAPERLESS_URL ou PAPERLESS_TOKEN absent de $fichier_conf"; exit $UNKNOWN; }

# Appelle GET <chemin> de l'API et range la réponse JSON dans la variable
# nommée en 2e argument ; sort en UNKNOWN sur erreur réseau ou HTTP.
appeler_api() {
    local chemin=$1 reponse code
    reponse=$(curl -s --max-time "$timeout_api" -w '\n%{http_code}' \
        --config <(option_curl header "Authorization: Token ${PAPERLESS_TOKEN}") -H "Accept: application/json" \
        "${PAPERLESS_URL%/}${chemin}" 2>/dev/null)
    code=$(tail -n1 <<< "$reponse")
    reponse=$(sed '$d' <<< "$reponse")
    case "$code" in
        200) ;;
        000) echo "UNKNOWN - API Paperless injoignable (${PAPERLESS_URL})"; exit $UNKNOWN ;;
        401|403) echo "UNKNOWN - Jeton API Paperless refusé (HTTP ${code})"; exit $UNKNOWN ;;
        *) echo "UNKNOWN - API Paperless : HTTP ${code} sur ${chemin}"; exit $UNKNOWN ;;
    esac
    jq -e 'type == "object"' <<< "$reponse" &>/dev/null || { echo "UNKNOWN - Réponse non JSON sur ${chemin}"; exit $UNKNOWN; }
    printf -v "$2" '%s' "$reponse"
}

appeler_api "/api/status/" json_statut
appeler_api "/api/tasks/?status=failure&acknowledged=false&ordering=-date_created&page_size=100" json_echecs
appeler_api "/api/tasks/?status=started&acknowledged=false&page_size=100" json_en_cours
if ! jq -e '.database.status and .tasks' <<< "$json_statut" &>/dev/null || ! jq -e 'has("results")' <<< "$json_echecs" &>/dev/null || ! jq -e 'has("results")' <<< "$json_en_cours" &>/dev/null; then
    echo "UNKNOWN - Réponse incomplète de l'API Paperless (droits du jeton ou version à vérifier)"
    exit $UNKNOWN
fi

etat_final=$OK
details=""
# Retient un défaut : niveau (1/2) et message
signaler() {
    (( $1 > etat_final )) && etat_final=$1
    details+="$2 / "
}

# ── Santé de l'application ─────────────────────────────────────────────────
while IFS=$'\x1f' read -r niveau composant statut erreur; do
    [[ -z "$composant" ]] && continue
    signaler "$niveau" "${composant} ${statut}${erreur:+ (${erreur})}"
done < <(jq -r '
    [ ["base de données", .database.status, .database.error, 2],
      ["Redis", .tasks.redis_status, .tasks.redis_error, 2],
      ["Celery", .tasks.celery_status, .tasks.celery_error, 2],
      ["index de recherche", .tasks.index_status, .tasks.index_error, 1],
      ["classifieur", .tasks.classifier_status, .tasks.classifier_error, 1],
      ["contrôle de cohérence", .tasks.sanity_check_status, .tasks.sanity_check_error, 1] ][]
    | select(.[1] != null and .[1] != "OK")
    | [ (.[3] | tostring), .[0], .[1], ((.[2] // "") | tostring | .[0:120]) ] | join("\u001f")
' <<< "$json_statut")

# ── Imports en échec (doublons exclus) ─────────────────────────────────────
# Un échec dont le fichier se retrouve dans Paperless (même nom d'origine,
# réimporté depuis) n'est plus un document manquant : compté à part, sans
# alerte. Seuls les documents réellement absents déclenchent le WARNING.
nb_echecs=0
nb_reimportes=0
liste_echecs=""
while IFS=$'\x1f' read -r fichier date_echec; do
    [[ -z "$fichier" ]] && continue
    present=$(curl -s --max-time "$timeout_api" -G \
        --config <(option_curl header "Authorization: Token ${PAPERLESS_TOKEN}") -H "Accept: application/json" \
        --data-urlencode "original_filename__iexact=${fichier}" --data-urlencode "page_size=1" \
        "${PAPERLESS_URL%/}/api/documents/" 2>/dev/null | jq -r '.count // 0' 2>/dev/null)
    if (( ${present:-0} > 0 )); then
        (( nb_reimportes++ ))
        continue
    fi
    (( nb_echecs++ ))
    (( nb_echecs <= 5 )) && liste_echecs+="${fichier} (${date_echec}), "
done < <(jq -r '
    .results[] | (.result_data // {}) as $r
    | select(($r | type) != "object" or ($r.duplicate_of == null))
    | ((.input_data // {}) | if type == "string" then (fromjson? // {}) else . end) as $e
    | [ ($e.filename // ""), .date_created[0:10] ] | join("\u001f")
' <<< "$json_echecs")
nb_doublons=$(jq '[ .results[] | select((.result_data | type) == "object" and .result_data.duplicate_of != null) ] | length' <<< "$json_echecs")
(( nb_echecs > 0 )) && signaler 1 "${nb_echecs} document(s) en échec d'import absent(s) de Paperless : ${liste_echecs%, }$( (( nb_echecs > 5 )) && echo ", …")"

# ── Tâches bloquées ────────────────────────────────────────────────────────
# TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
nb_bloquees=$(TZ=UTC jq --argjson limite "$(( $(date +%s) - age_bloquee * 60 ))" '
    # Date ISO avec décalage (+02:00) : jq ignore %z, le décalage est retiré à la main
    [ .results[] | (.date_started // .date_created)
      | ((.[0:19] + "Z" | fromdateiso8601) - ((.[-6:-5] + "1" | tonumber) * ((.[-5:-3] | tonumber) * 3600 + (.[-2:] | tonumber) * 60)))
      | select(. < $limite) ] | length
' <<< "$json_en_cours" 2>/dev/null)
(( ${nb_bloquees:-0} > 0 )) && signaler 1 "${nb_bloquees} tâche(s) en cours depuis plus de ${age_bloquee} min (file bloquée ?)"

version=$(jq -r '.pngx_version // "?"' <<< "$json_statut")
perfdata="'imports_en_echec'=${nb_echecs:-0};1;;0 'echecs_reimportes'=${nb_reimportes:-0};;;0 'taches_bloquees'=${nb_bloquees:-0};1;;0 'doublons_ignores'=${nb_doublons:-0};;;0"

case $etat_final in
    2) echo "CRITICAL - Paperless ${version} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - Paperless ${version} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - Paperless ${version} sain, aucun document manquant ni tâche bloquée (${nb_reimportes:-0} échec(s) ancien(s) réimporté(s) depuis, ${nb_doublons:-0} doublon(s)) | ${perfdata}" ;;
esac
exit $etat_final
