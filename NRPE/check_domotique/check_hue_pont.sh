#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hue_pont.sh
# Description : Santé du bridge Hue via l'API v2 : disponibilité et temps de
#               réponse de /clip/v2/resource/bridge, version logicielle du
#               bridge, et mises à jour des appareils
#               (device_software_update) :
#                 install_failed            → WARNING
#                 autres états ≠ no_update  → signalés, sans alerte
#               (update_pending, update_available, ready_to_install,
#               installing : le bridge installe seul ; update_pending, absent
#               de la spécification openhue, est renvoyé pour un appareil
#               injoignable qui attend sa mise à jour).
#               Services Internet du bridge (API v1 /config, absents de la v2) :
#               internet, remoteaccess (cloud Hue : commande vocale Google et
#               application hors de la maison), time, swupdate ≠ connected →
#               WARNING. Canal Zigbee ≠ -z (25) → CRITICAL : les interrupteurs
#               NodOn sans pile ne suivent pas un changement de canal.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_hue_pont.sh -H <bridge_ip> [-T <token>] [-w <s>] [-c <s>] [-z <canal>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (2 s / 5 s) :
#   ./check_hue_pont.sh -H 10.172.120.225
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Hôte = bridge Hue, clé dans /etc/centreon/hue_credentials.conf (TOKEN_HUE).
#   Commande Centreon :
#   /usr/lib/centreon/plugins/check_hue_pont.sh -H $HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <bridge_ip> [-T <token>] [-w <s>] [-c <s>] [-z <canal>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du bridge Hue (obligatoire)"
    echo "  -T  Clé d'application (token) Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -w  Temps de réponse de l'API déclenchant le WARNING, en secondes (défaut: 2)"
    echo "  -c  Idem pour le CRITICAL, en secondes (défaut: 5)"
    echo "  -z  Canal Zigbee attendu (défaut: 25)"
    echo "  -t  Timeout des appels API en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Bridge joignable, aucune mise à jour en échec"
    echo "  1 = WARNING  Réponse lente (-w), mise à jour d'appareil en échec, service Internet du bridge coupé"
    echo "  2 = CRITICAL Réponse plus lente que -c, ou canal Zigbee différent de -z"
    echo "  3 = UNKNOWN  Bridge injoignable, clé refusée, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
hote=""
token=""
timeout_api=10
seuil_warning=2
seuil_critique=5
canal_attendu=25

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:T:w:c:z:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        T) token="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        z) canal_attendu="$OPTARG" ;;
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

[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critique" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuils -w/-c non entiers"; exit $STATE_UNKNOWN; }

# ── Appels API v2 (le premier est chronométré, verrou exclu) ──────────────
prendre_verrou
debut=$(date +%s%N)
appeler_hue "bridge" json_pont
duree_ms=$(( ($(date +%s%N) - debut) / 1000000 ))
appeler_hue "device" json_appareils
appeler_hue "device_software_update" json_maj

# ── Configuration v1 : services Internet et canal Zigbee ──────────────────
# L'API v2 n'expose pas l'état des services Internet du bridge : lecture de
# /api/<token>/config (v1, HTTP). Avec une clé refusée, /config ne renvoie
# qu'une configuration publique, sans internetservices.
config_v1=$(curl -s --max-time "$timeout_api" --connect-timeout 5 --config <(option_curl url "http://${hote}/api/${token}/config") 2>/dev/null)
liberer_verrou
if ! jq -e '.internetservices | type == "object"' <<< "$config_v1" &>/dev/null; then
    echo "UNKNOWN - Configuration v1 du bridge illisible sur ${hote} (clé refusée ou réponse inattendue)"
    exit $STATE_UNKNOWN
fi
services_ko=$(jq -r '{ internet: "Internet", remoteaccess: "accès distant (cloud Hue, commande vocale)", time: "heure", swupdate: "mises à jour" } as $libelle
    | .internetservices | to_entries | map(select(.value != "connected") | "\($libelle[.key] // .key) \(.value)") | join(", ")' <<< "$config_v1")
canal=$(jq -r '.zigbeechannel // empty' <<< "$config_v1")

# ── Analyse ────────────────────────────────────────────────────────────────
# Ligne 1 : version du bridge<US>modèle. Lignes suivantes, une par appareil
# dont l'état de mise à jour n'est pas no_update : état<US>nom<US>problèmes.
resultat=$(jq -rn --slurpfile a <(echo "$json_appareils") --slurpfile m <(echo "$json_maj") '
    ($a[0].data | map({ (.id): (.metadata.name // "?") }) | add // {}) as $nom |
    ([ $a[0].data[] | select(any(.services[]?; .rtype == "bridge")) ][0] // {}) as $pont |
    ([ ($pont.product_data.software_version // "?"), ($pont.product_data.model_id // "?") ] | join("\u001f")),
    ($m[0].data[] | select((.state // "no_update") != "no_update")
      | [ .state, ($nom[.owner.rid] // "?"), ((.problems // []) | join(", ")) ] | join("\u001f"))
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${hote}"
    exit $STATE_UNKNOWN
fi

IFS=$'\x1f' read -r version modele <<< "$(head -n1 <<< "$resultat")"
etat_final=$STATE_OK
echecs=""
attentes=""
nb_attente=0
while IFS=$'\x1f' read -r etat nom problemes; do
    [[ -z "$etat" ]] && continue
    if [[ "$etat" == "install_failed" ]]; then
        etat_final=$STATE_WARNING
        echecs+="${nom}${problemes:+ (${problemes})}, "
    else
        (( nb_attente++ ))
        attentes+="${nom} (${etat}), "
    fi
done < <(tail -n +2 <<< "$resultat")

(( duree_ms >= seuil_critique * 1000 )) && etat_final=$STATE_CRITICAL
(( etat_final < STATE_WARNING && duree_ms >= seuil_warning * 1000 )) && etat_final=$STATE_WARNING
[[ -n "$services_ko" ]] && (( etat_final < STATE_WARNING )) && etat_final=$STATE_WARNING
[[ -n "$canal" && "$canal" != "$canal_attendu" ]] && etat_final=$STATE_CRITICAL

message="Bridge ${modele} version ${version}, API v2 en ${duree_ms} ms"
[[ -n "$canal" && "$canal" != "$canal_attendu" ]] && message+=" / CANAL ZIGBEE ${canal} au lieu de ${canal_attendu} (interrupteurs NodOn muets)"
[[ -n "$services_ko" ]] && message+=" / services Internet en défaut : ${services_ko}"
[[ -z "$services_ko" && "$canal" == "$canal_attendu" ]] && message+=", Internet OK, canal Zigbee ${canal}"
[[ -n "$echecs" ]] && message+=" / mise à jour en échec : ${echecs%, }"
[[ -n "$attentes" ]] && message+=" / mise(s) à jour en attente : ${attentes%, }"
perfdata="'temps_reponse'=${duree_ms}ms;$(( seuil_warning * 1000 ));$(( seuil_critique * 1000 ));0 'maj_en_attente'=${nb_attente};;;0 'canal_zigbee'=${canal:-0};;;0"

case $etat_final in
    2) echo "CRITICAL - ${message} | ${perfdata}" ;;
    1) echo "WARNING - ${message} | ${perfdata}" ;;
    *) echo "OK - ${message} | ${perfdata}" ;;
esac
exit $etat_final
