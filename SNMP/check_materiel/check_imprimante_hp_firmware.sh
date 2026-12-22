#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_imprimante_hp_firmware.sh
# Description : Surveille les mises à jour du micrologiciel d'une imprimante
#               HP à serveur web embarqué récent (API CDM, /cdm/...) : lance
#               la même recherche que le bouton de l'EWS, puis signale une
#               version disponible et non installée depuis plus de -w jours,
#               une mise à jour automatique désactivée, un échec de la
#               dernière installation ou un mode de récupération.
#               La mise à jour automatique étant normalement active, une
#               version disponible n'est un défaut que si elle traîne :
#               l'ancienneté est mesurée depuis la première fois où la sonde
#               a vu chaque version (fichier d'état par imprimante, -d).
#               Pas de SNMP : la Printer MIB ne publie que la version
#               installée, jamais la version disponible.
#               Le jeton d'accès est mis en cache pendant sa validité, partagé
#               avec check_imprimante_hp_journal.sh : chaque connexion inscrit
#               « Admin Login Successful » au journal de l'imprimante.
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_imprimante_hp_firmware.sh -H <ip> [-w <jours>] [-c <jours>] [-d <répertoire>] [-t <timeout>] [-n]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (14 j / 60 j) :
#   ./check_imprimante_hp_firmware.sh -H 10.172.120.162
#
#   Sans relancer de recherche (lecture du dernier résultat seul) :
#   ./check_imprimante_hp_firmware.sh -H 10.172.120.162 -n
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_imprimante_hp_firmware.sh -H $HOSTADDRESS$
#
# =============================================================================

export LC_ALL=C

readonly CREDS_FILE="/etc/centreon/hp_ews_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# ── Fonctions ──────────────────────────────────────────────────────────────

# Traduit un code de sortie curl en message explicite (voir curl(1), EXIT CODES).
traduire_erreur_curl() {
    case $1 in
        6)  echo "résolution DNS impossible" ;;
        7)  echo "connexion impossible (imprimante éteinte ou injoignable)" ;;
        28) echo "timeout, aucune réponse dans le délai imparti" ;;
        35) echo "échec de négociation SSL/TLS" ;;
        52) echo "réponse vide du serveur" ;;
        56) echo "réception réseau échouée" ;;
        *)  echo "erreur curl non répertoriée (voir man curl, EXIT CODES)" ;;
    esac
}

# Appelle l'API CDM : <méthode> <chemin> <variable de retour> [corps JSON].
# Jeton et corps passent par la configuration curl lue sur stdin, pour ne
# jamais apparaître dans la liste des processus. Le résultat est rangé dans
# la variable nommée (pas de $(…) : un exit dans un sous-shell ne
# terminerait pas la sonde).
# Obtient un jeton OAuth2 (grant password) et le met en cache jusqu'à
# 60 s avant son expiration ; le cache est partagé par toutes les sondes
# CDM de la même imprimante.
obtenir_jeton() {
    local cache="${repertoire_etat}/check_imprimante_hp_jeton_${hote//[^A-Za-z0-9._-]/_}"
    local reponse code_curl duree expiration
    if [[ -r "$cache" ]]; then
        IFS=$'\x1f' read -r expiration jeton < "$cache"
        [[ "$expiration" =~ ^[0-9]+$ && -n "$jeton" ]] && (( expiration > $(date +%s) )) && return 0
    fi
    reponse=$(printf 'grant_type=password&username=%s&password=%s' \
            "$(jq -rn --arg v "$UTILISATEUR_EWS" '$v|@uri')" "$(jq -rn --arg v "$MOT_DE_PASSE_EWS" '$v|@uri')" \
        | curl -s -k -X POST --max-time "$timeout_api" --connect-timeout 5 \
            -H 'Content-Type: application/x-www-form-urlencoded' --data @- \
            "https://${hote}/cdm/oauth2/v1/token" 2>/dev/null)
    code_curl=$?
    if [[ $code_curl -ne 0 ]]; then
        echo "UNKNOWN - EWS injoignable sur ${hote} (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
        exit $STATE_UNKNOWN
    fi
    jeton=$(jq -r '.access_token // empty' <<< "$reponse" 2>/dev/null)
    [[ -z "$jeton" ]] && { echo "UNKNOWN - Authentification EWS refusée sur ${hote} (mot de passe administrateur changé ?)"; exit $STATE_UNKNOWN; }
    duree=$(jq -r '.expires_in // 0' <<< "$reponse" 2>/dev/null)
    [[ "$duree" =~ ^[0-9]+$ ]] || duree=0
    if (( duree > 120 )); then
        ( umask 077; printf '%s\x1f%s\n' "$(( $(date +%s) + duree - 60 ))" "$jeton" > "$cache" ) 2>/dev/null
    fi
    return 0
}

# Appelle l'API CDM : <méthode> <chemin> <variable de retour> [corps JSON].
# Jeton et corps passent par la configuration curl lue sur stdin, pour ne
# jamais apparaître dans la liste des processus. Le résultat est rangé dans
# la variable nommée (pas de $(…) : un exit dans un sous-shell ne
# terminerait pas la sonde). Un 401 (jeton révoqué, imprimante redémarrée)
# vide le cache et retente une fois.
appeler_cdm() {
    local methode=$1 chemin=$2 corps=${4:-} reponse code_curl code_http essai
    for essai in 1 2; do
        reponse=$( {
            printf 'header = "Authorization: Bearer %s"\n' "$jeton"
            [[ -n "$corps" ]] && printf 'header = "Content-Type: application/json"\ndata = "%s"\n' "${corps//\"/\\\"}"
        } | curl -s -k -K - -X "$methode" --max-time "$timeout_api" --connect-timeout 5 \
            -w '\n%{http_code}' "https://${hote}${chemin}" 2>/dev/null)
        code_curl=$?
        if [[ $code_curl -ne 0 ]]; then
            echo "UNKNOWN - EWS injoignable sur ${hote} (${chemin}) (curl exit: ${code_curl} - $(traduire_erreur_curl "$code_curl"))"
            exit $STATE_UNKNOWN
        fi
        code_http=${reponse##*$'\n'}
        reponse=${reponse%$'\n'*}
        [[ "$code_http" != "401" || $essai -eq 2 ]] && break
        rm -f "${repertoire_etat}/check_imprimante_hp_jeton_${hote//[^A-Za-z0-9._-]/_}"
        obtenir_jeton
    done
    if [[ ! "$code_http" =~ ^2 ]]; then
        echo "UNKNOWN - EWS ${hote} : HTTP ${code_http} sur ${methode} ${chemin}"
        exit $STATE_UNKNOWN
    fi
    printf -v "$3" '%s' "$reponse"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -H <ip> [-w <jours>] [-c <jours>] [-d <répertoire>] [-t <timeout>] [-n]"
    echo ""
    echo "  -H  Adresse IP de l'imprimante (obligatoire)"
    echo "  -w  Ancienneté d'une version disponible non installée déclenchant le WARNING, en jours (défaut: 14)"
    echo "  -c  Idem pour le CRITICAL, en jours (défaut: 60 ; 0 = jamais CRITICAL)"
    echo "  -d  Répertoire du fichier d'état (première détection de chaque version) et du cache du jeton (défaut: /var/tmp)"
    echo "  -t  Timeout de chaque appel HTTPS en secondes (défaut: 15)"
    echo "  -n  Ne pas lancer de recherche : lire le dernier résultat connu de l'imprimante"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_EWS et MOT_DE_PASSE_EWS (compte administrateur EWS)"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Micrologiciel à jour, ou version disponible depuis moins de -w jours, ou installation en cours"
    echo "  1 = WARNING  Version disponible depuis plus de -w jours, mise à jour automatique désactivée, ou recherche en échec"
    echo "  2 = CRITICAL Version disponible depuis plus de -c jours, dernière installation en échec, ou mode de récupération"
    echo "  3 = UNKNOWN  EWS injoignable, authentification refusée, réponse inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
hote=""
seuil_warning=14
seuil_critique=60
repertoire_etat="/var/tmp"
timeout_api=15
lancer_recherche=1

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:w:c:d:t:nh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        d) repertoire_etat="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        n) lancer_recherche=0 ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $STATE_UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse IP de l'imprimante manquante (-H)"; exit $STATE_UNKNOWN; }
[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critique" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuils -w/-c non entiers"; exit $STATE_UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"; exit $STATE_UNKNOWN; }

[[ -r "$CREDS_FILE" ]] || { echo "UNKNOWN - Fichier credentials EWS illisible : $CREDS_FILE"; exit $STATE_UNKNOWN; }
source "$CREDS_FILE"
if [[ -z "${UTILISATEUR_EWS:-}" || -z "${MOT_DE_PASSE_EWS:-}" ]]; then
    echo "UNKNOWN - Variables UTILISATEUR_EWS ou MOT_DE_PASSE_EWS absentes dans $CREDS_FILE"
    exit $STATE_UNKNOWN
fi

fichier_etat="${repertoire_etat}/check_imprimante_hp_firmware_${hote//[^A-Za-z0-9._-]/_}.etat"
seuil_critique_perf=$seuil_critique
(( seuil_critique == 0 )) && seuil_critique_perf=""

# ── Authentification (OAuth2, grant password, compte administrateur) ──────
obtenir_jeton

# ── Lecture de l'état de l'imprimante ──────────────────────────────────────
appeler_cdm GET /cdm/system/v1/identity json_identite
appeler_cdm GET /cdm/firmwareUpdate/v2/configuration json_config

version_actuelle=$(jq -r '.firmwareVersion // empty' <<< "$json_identite" 2>/dev/null)
modele=$(jq -r '.makeAndModel.name // .makeAndModel.base // "imprimante HP"' <<< "$json_identite" 2>/dev/null)
[[ -z "$version_actuelle" ]] && { echo "UNKNOWN - Version du micrologiciel introuvable (/cdm/system/v1/identity)"; exit $STATE_UNKNOWN; }
maj_auto=$(jq -r '.autoUpdateEnabled | select(. != null)' <<< "$json_config" 2>/dev/null)

# ── Recherche d'une nouvelle version ───────────────────────────────────────
# PATCH state=processing = bouton « Rechercher » de l'EWS ; la recherche
# aboutit en quelques secondes (constaté le 2026-10-24). Une recherche déjà
# en cours (state=processing) est simplement attendue.
if (( lancer_recherche )); then
    appeler_cdm PATCH /cdm/firmwareUpdate/v2/updateCheck ignore '{"version":"2.4.0","state":"processing"}'
fi
for (( essai = 0; essai < 12; essai++ )); do
    appeler_cdm GET /cdm/firmwareUpdate/v2/updateCheck json_recherche
    [[ $(jq -r '.state // empty' <<< "$json_recherche" 2>/dev/null) != "processing" ]] && break
    sleep 2
done
etat_recherche=$(jq -r '.state // empty' <<< "$json_recherche" 2>/dev/null)
resultat_recherche=$(jq -r '.lastResult // empty' <<< "$json_recherche" 2>/dev/null)
version_disponible=$(jq -r '.availableVersion // empty' <<< "$json_recherche" 2>/dev/null)
raison_echec=$(jq -r '.failureReason // empty' <<< "$json_recherche" 2>/dev/null)

appeler_cdm GET /cdm/firmwareUpdate/v2/updateStatus json_statut
etat_maj=$(jq -r '.state // empty' <<< "$json_statut" 2>/dev/null)
resultat_maj=$(jq -r '.lastUpdateResult // empty' <<< "$json_statut" 2>/dev/null)
version_cible=$(jq -r '.toVersion // empty' <<< "$json_statut" 2>/dev/null)
date_maj=$(jq -r '.lastUpdateTimeStamp // empty' <<< "$json_statut" 2>/dev/null)
mode_recuperation=$(jq -r '.recoveryMode // "false"' <<< "$json_statut" 2>/dev/null)

# ── Ancienneté de la version disponible (fichier d'état) ──────────────────
maintenant=$(date +%s)
jours_attente=0
if [[ "$resultat_recherche" == "updateAvailable" && -n "$version_disponible" ]]; then
    premiere_vue=""
    if [[ -f "$fichier_etat" ]]; then
        IFS=$'\x1f' read -r version_memo premiere_vue < "$fichier_etat"
        [[ "$version_memo" != "$version_disponible" ]] && premiere_vue=""
    fi
    if [[ ! "$premiere_vue" =~ ^[0-9]+$ ]]; then
        premiere_vue=$maintenant
        printf '%s\x1f%s\n' "$version_disponible" "$premiere_vue" > "$fichier_etat" 2>/dev/null \
            || { echo "UNKNOWN - Fichier d'état non inscriptible : $fichier_etat"; exit $STATE_UNKNOWN; }
    fi
    jours_attente=$(( (maintenant - premiere_vue) / 86400 ))
elif [[ "$resultat_recherche" == "versionUpToDate" ]]; then
    rm -f "$fichier_etat" 2>/dev/null
fi

# ── Évaluation ─────────────────────────────────────────────────────────────
code=$STATE_OK
messages=()

if [[ "$mode_recuperation" == "true" ]]; then
    code=$STATE_CRITICAL
    messages+=("imprimante en mode de récupération du micrologiciel")
fi

# Un échec n'est retenu que si la version visée n'est pas celle installée :
# un échec suivi d'une réinstallation réussie laisse lastUpdateResult à jour.
if [[ "$resultat_maj" == "failed" && "$version_cible" != "$version_actuelle" ]]; then
    code=$STATE_CRITICAL
    messages+=("échec de l'installation de ${version_cible:-la dernière version} le ${date_maj:-?}")
fi

case "$etat_maj" in
    idle|"") ;;
    *) messages+=("mise à jour en cours (${etat_maj})") ;;
esac

case "$resultat_recherche" in
    updateAvailable)
        texte="version ${version_disponible:-?} disponible depuis ${jours_attente} j"
        if (( seuil_critique > 0 && jours_attente >= seuil_critique )); then
            code=$STATE_CRITICAL
        elif (( jours_attente >= seuil_warning )); then
            (( code < STATE_WARNING )) && code=$STATE_WARNING
        fi
        messages+=("$texte")
        ;;
    versionUpToDate) ;;
    failed)
        (( code < STATE_WARNING )) && code=$STATE_WARNING
        messages+=("la recherche de mise à jour a échoué (${raison_echec:-raison inconnue})")
        ;;
    *)
        if [[ "$etat_recherche" == "processing" ]]; then
            messages+=("recherche toujours en cours après 24 s")
        else
            (( code < STATE_WARNING )) && code=$STATE_WARNING
            messages+=("résultat de recherche inattendu (${resultat_recherche:-vide})")
        fi
        ;;
esac

if [[ "$maj_auto" == "false" ]]; then
    (( code < STATE_WARNING )) && code=$STATE_WARNING
    messages+=("mise à jour automatique désactivée")
fi

case $code in
    0) libelle="OK" ;;
    1) libelle="WARNING" ;;
    *) libelle="CRITICAL" ;;
esac

if (( ${#messages[@]} == 0 )); then
    detail="micrologiciel ${version_actuelle} à jour"
else
    detail="micrologiciel ${version_actuelle} / $(printf '%s / ' "${messages[@]}")"
    detail=${detail% / }
fi

echo "${libelle} - ${modele} : ${detail} | 'anciennete_j'=${jours_attente};${seuil_warning};${seuil_critique_perf};0"
echo "Dernière installation : ${version_cible:-?} le ${date_maj:-?} (${resultat_maj:-?})"
echo "Mise à jour automatique : ${maj_auto:-?}"
exit $code
