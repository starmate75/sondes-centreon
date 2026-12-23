#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hue_connectivite.sh
# Description : Supervise la connectivité Zigbee de tous les appareils Hue
#               (ampoules, prises, capteurs, interrupteurs) via l'API v2 du
#               bridge (zigbee_connectivity) :
#                 connected, unidirectional_incoming → OK
#                 connectivity_issue                 → WARNING
#                 disconnected                       → CRITICAL
#                 valeur inconnue                    → WARNING
#               Couvre ce que check_hue_ampoules_globale.sh ne voit pas
#               (capteurs, interrupteurs) ; le niveau de batterie est ajouté
#               au message, une pile vide expliquant souvent la perte.
# Date        : 2026-12-23
# Version     : 1.3
# Usage       : ./check_hue_connectivite.sh -H <bridge_ip> [-T <token>] [-x <app1,app2>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification de tous les appareils :
#   ./check_hue_connectivite.sh -H 10.172.120.225
#
#   En excluant un appareil rangé :
#   ./check_hue_connectivite.sh -H 10.172.120.225 -x "Hue go 1"
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Hôte = bridge Hue, clé dans /etc/centreon/hue_credentials.conf (TOKEN_HUE).
#   Commande Centreon :
#   /usr/lib/centreon/plugins/check_hue_connectivite.sh -H $HOSTADDRESS$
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
    echo "Usage : $(basename "$0") -H <bridge_ip> [-T <token>] [-x <app1,app2>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP du bridge Hue (obligatoire)"
    echo "  -T  Clé d'application (token) Hue (défaut : TOKEN_HUE de /etc/centreon/hue_credentials.conf)"
    echo "  -x  Appareils exclus, noms exacts séparés par des virgules (défaut: aucun)"
    echo "  -t  Timeout des appels API en secondes (défaut: 10)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les appareils sont connectés"
    echo "  1 = WARNING  Au moins un appareil en connectivity_issue (ou état inconnu)"
    echo "  2 = CRITICAL Au moins un appareil disconnected"
    echo "  3 = UNKNOWN  Bridge injoignable, clé refusée, ou erreur inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
hote=""
token=""
timeout_api=10
exclus=""

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:T:x:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        T) token="$OPTARG" ;;
        x) exclus="$OPTARG" ;;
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
appeler_hue "device" json_appareils
appeler_hue "zigbee_connectivity" json_zigbee
appeler_hue "device_power" json_alim
liberer_verrou

# ── Analyse ────────────────────────────────────────────────────────────────
# Ligne 1 : nombre d'appareils évalués. Lignes suivantes, une par appareil
# non connecté : état (1/2)<US>nom<US>produit<US>statut<US>batterie ("" si secteur).
resultat=$(jq -rn --arg exclus "$exclus" \
    --slurpfile a <(echo "$json_appareils") --slurpfile z <(echo "$json_zigbee") --slurpfile p <(echo "$json_alim") '
    ($exclus | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $x |
    ($a[0].data | map({ (.id): { nom: (.metadata.name // "?"), produit: (.product_data.product_name // "") } }) | add // {}) as $app |
    ($p[0].data | map({ (.owner.rid): (.power_state.battery_level // null) }) | add // {}) as $bat |
    [ $z[0].data[] | . as $c | ($app[$c.owner.rid] // { nom: "?", produit: "" }) as $d
      | select(($d.nom | IN($x[])) | not)
      | { d: $d, statut: (.status // "inconnu"), bat: $bat[$c.owner.rid] } ] as $liste |
    ($liste | length | tostring),
    ($liste[] | select(.statut | IN("connected", "unidirectional_incoming") | not)
      | [ (if .statut == "disconnected" then 2 else 1 end | tostring), .d.nom, .d.produit, .statut,
          (if .bat == null then "" else (.bat | tostring) end) ] | join("\u001f"))
' 2>/dev/null)

if [[ $? -ne 0 || -z "$resultat" ]]; then
    echo "UNKNOWN - Réponse API illisible sur ${hote}"
    exit $STATE_UNKNOWN
fi

nb_total=$(head -n1 <<< "$resultat")
(( nb_total == 0 )) && { echo "UNKNOWN - Aucun appareil Hue retourné par ${hote}"; exit $STATE_UNKNOWN; }
etat_final=$STATE_OK
nb_defaut=0
details=""
while IFS=$'\x1f' read -r etat nom produit statut batterie; do
    [[ -z "$nom" ]] && continue
    (( nb_defaut++ ))
    (( etat > etat_final )) && etat_final=$etat
    details+="${nom}${produit:+ (${produit})} : ${statut}${batterie:+, batterie ${batterie} %} / "
done < <(tail -n +2 <<< "$resultat")

perfdata="'connectes'=$(( nb_total - nb_defaut ));;;0;${nb_total} 'en_defaut'=${nb_defaut};;;0;${nb_total}"
case $etat_final in
    2) echo "CRITICAL - ${nb_defaut} appareil(s) Hue hors réseau sur ${nb_total} : ${details% / } | ${perfdata}" ;;
    1) echo "WARNING - ${nb_defaut} appareil(s) Hue mal connecté(s) sur ${nb_total} : ${details% / } | ${perfdata}" ;;
    *) echo "OK - ${nb_total} appareil(s) Hue connecté(s) | ${perfdata}" ;;
esac
exit $etat_final
