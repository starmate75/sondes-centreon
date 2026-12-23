#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hue_automatisations.sh
# Description : Supervise les automatisations du bridge Hue (behavior_instance
#               de l'API v2 : routines, minuteries, comportements des
#               détecteurs de mouvement et des interrupteurs). Une
#               automatisation activée en état errored ne s'exécute plus,
#               sans rien signaler ailleurs → WARNING, avec son dernier
#               message d'erreur (last_error). Les automatisations désactivées
#               volontairement (enabled = false) ne sont pas évaluées.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_hue_automatisations.sh -H <bridge_ip> [-T <token>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification des automatisations :
#   ./check_hue_automatisations.sh -H 10.172.120.225
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Hôte = bridge Hue, clé dans /etc/centreon/hue_credentials.conf (TOKEN_HUE).
#   Commande Centreon :
#   /usr/lib/centreon/plugins/check_hue_automatisations.sh -H $HOSTADDRESS$
#
# =============================================================================

readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# ── Fonctions ──────────────────────────────────────────────────────────────

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

# Prend le verrou partagé par toutes les sondes Hue (même nom que
# check_hue_temperature.sh) : le bridge Hue supporte mal les requêtes
# concurrentes. Jitter aléatoire puis attente de 40 s au plus (timeout moteur
# 60 s) ; le verrou est rendu dès le dernier appel au bridge (liberer_verrou).
prendre_verrou() {
    local compteur=0
    VERROU="/tmp/hue_bridge_${hote//./_}.lock"
    sleep $(( RANDOM % 3 ))
    while ! mkdir "$VERROU" 2>/dev/null; do
        sleep 1
        (( compteur++ ))
        if (( compteur >= 40 )); then
            echo "UNKNOWN - Bridge Hue occupé (verrou non obtenu après 40 s)"
            exit $STATE_UNKNOWN
        fi
    done
    trap 'rmdir "$VERROU" 2>/dev/null' EXIT
}

# Rend le verrou dès que les appels au bridge sont faits : le traitement
# local n'a pas à bloquer les autres sondes Hue.
liberer_verrou() {
    rmdir "$VERROU" 2>/dev/null
    trap - EXIT
}

# Appelle GET /clip/v2/resource/<ressource> et range la réponse dans la
# variable nommée en 2e argument ; sort en UNKNOWN si le bridge est
# injoignable, refuse la clé ou renvoie des erreurs.
appeler_hue() {
    local ressource=$1 reponse code_curl erreur
    reponse=$(curl -sk --max-time "$timeout_api" --connect-timeout 5 \
        --config <(option_curl header "hue-application-key: ${token}") \
        "https://${hote}/clip/v2/resource/${ressource}" 2>/dev/null)
    code_curl=$?
    if [[ $code_curl -ne 0 || -z "$reponse" ]]; then
        echo "UNKNOWN - Bridge Hue injoignable sur ${hote} (${ressource}, curl exit: ${code_curl})"
        exit $STATE_UNKNOWN
    fi
    if ! jq -e '(.data | type == "array") and ((.errors // []) | length == 0)' <<< "$reponse" &>/dev/null; then
        erreur=$(jq -r '[.errors[]?.description] | join(", ")' <<< "$reponse" 2>/dev/null)
        echo "UNKNOWN - Erreur de l'API Hue (${ressource}) sur ${hote} : ${erreur:-réponse inattendue}"
        exit $STATE_UNKNOWN
    fi
    printf -v "$2" '%s' "$reponse"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -H <bridge_ip> [-T <token>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du bridge Hue (obligatoire)"
    echo "  -T  Clé d'application (token) Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -t  Timeout des appels API en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Toutes les automatisations activées tournent"
    echo "  1 = WARNING  Au moins une automatisation activée en erreur (errored)"
    echo "  3 = UNKNOWN  Bridge injoignable, clé refusée, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
hote=""
token=""
timeout_api=10

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:T:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        T) token="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# ── Vérification des arguments obligatoires ────────────────────────────────
# Sans -T, la clé vient du fichier : elle n'apparaît pas dans la liste des processus
if [[ -z "${token:-}" && -r /etc/centreon/hue_credentials.conf ]]; then
    # shellcheck source=/dev/null
    source /etc/centreon/hue_credentials.conf
    token="${TOKEN_HUE:-}"
fi
[[ -z "${hote:-}" || -z "${token:-}" ]] && { echo "UNKNOWN - Adresse du bridge (-H) ou clé Hue manquante (-T, ou TOKEN_HUE dans /etc/centreon/hue_credentials.conf)"; exit $STATE_UNKNOWN; }
if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

# ── Appels API v2 ──────────────────────────────────────────────────────────
prendre_verrou
appeler_hue "behavior_instance" json_instances
appeler_hue "behavior_script" json_scripts
liberer_verrou

# ── Analyse ────────────────────────────────────────────────────────────────
# Ligne 1 : activées<US>désactivées<US>en cours d'initialisation.
# Lignes suivantes, une par automatisation activée en erreur :
# nom<US>type (script)<US>dernière erreur.
resultat=$(jq -rn --slurpfile i <(echo "$json_instances") --slurpfile s <(echo "$json_scripts") '
    ($s[0].data | map({ (.id): (.metadata.name // "?") }) | add // {}) as $script |
    [ $i[0].data[] | select(.enabled == true) ] as $actives |
    ([ ($actives | length), ([ $i[0].data[] | select(.enabled != true) ] | length),
       ([ $actives[] | select(.status == "initializing") ] | length) ] | map(tostring) | join("\u001f")),
    ($actives[] | select(.status == "errored")
      | [ (.metadata.name // "?"), ($script[.script_id] // "?"), (.last_error // "") ] | join("\u001f"))
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${hote}"
    exit $STATE_UNKNOWN
fi

IFS=$'\x1f' read -r nb_actives nb_desactivees nb_init <<< "$(head -n1 <<< "$resultat")"
nb_erreur=0
details=""
while IFS=$'\x1f' read -r nom script erreur; do
    [[ -z "$nom" ]] && continue
    (( nb_erreur++ ))
    details+="${nom} (${script})${erreur:+ : ${erreur}} / "
done < <(tail -n +2 <<< "$resultat")

perfdata="'en_erreur'=${nb_erreur};;;0;${nb_actives} 'actives'=${nb_actives};;;0 'desactivees'=${nb_desactivees};;;0"
if (( nb_erreur > 0 )); then
    echo "WARNING - ${nb_erreur} automatisation(s) Hue en erreur sur ${nb_actives} activée(s) : ${details% / } | ${perfdata}"
    exit $STATE_WARNING
fi
complement=""
(( nb_init > 0 )) && complement=", dont ${nb_init} en initialisation"
echo "OK - ${nb_actives} automatisation(s) Hue activée(s) sans erreur${complement}, ${nb_desactivees} désactivée(s) | ${perfdata}"
exit $STATE_OK
