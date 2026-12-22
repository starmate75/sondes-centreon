#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_imprimante_hp_journal.sh
# Description : Lit le journal d'une imprimante HP à serveur web embarqué
#               récent (API CDM, compte administrateur) sur une fenêtre
#               glissante (-f heures). Deux modes :
#               - evenements : erreurs (WARNING) et événements critiques
#                 (CRITICAL) du journal système, avec leur code HP. Les
#                 événements émis pendant une mise à jour du micrologiciel
#                 (téléchargement → installation + 15 min) sont ignorés : la
#                 mise à jour en produit à chaque fois (constaté le 07/07/2026).
#                 Les codes de l'enregistrement au cloud HP (F0.03.09.*,
#                 échecs mensuels sans effet sur l'imprimante) sont exclus
#                 par défaut (-x).
#               - travaux : impressions, copies et numérisations terminées en
#                 échec. Un travail interrompu par l'imprimante apparaît
#                 « cancelled », comme une annulation volontaire : il n'est
#                 compté en échec que si un événement d'erreur porte son
#                 identifiant (cas du bourrage du chargeur ADF_LOAD_FAIL).
#               Pas de SNMP : la Printer MIB ne publie que l'état du moment,
#               jamais l'historique.
#               Le jeton d'accès est mis en cache pendant sa validité : chaque
#               connexion inscrit « Admin Login Successful » au journal.
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_imprimante_hp_journal.sh -H <ip> -m <evenements|travaux> [-f <heures>] [-x <regex>] [-d <répertoire>] [-t <timeout>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Erreurs du journal système sur les dernières 24 h :
#   ./check_imprimante_hp_journal.sh -H 10.172.120.162 -m evenements
#
#   Travaux en échec sur les dernières 48 h :
#   ./check_imprimante_hp_journal.sh -H 10.172.120.162 -m travaux -f 48
#
#   Sans exclusion de codes :
#   ./check_imprimante_hp_journal.sh -H 10.172.120.162 -m evenements -x ''
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_imprimante_hp_journal.sh -H $HOSTADDRESS$ -m $_SERVICEMODE$
#
# =============================================================================

export LC_ALL=C

readonly CREDS_FILE="/etc/centreon/hp_ews_credentials.conf"
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly MARGE_MAJ=900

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

# Appelle l'API CDM en GET : <chemin> <variable de retour>. Un 401 (jeton
# révoqué, imprimante redémarrée) vide le cache et retente une fois.
appeler_cdm() {
    local chemin=$1 reponse code_curl code_http essai
    for essai in 1 2; do
        reponse=$(printf 'header = "Authorization: Bearer %s"\n' "$jeton" \
            | curl -s -k -K - --max-time "$timeout_api" --connect-timeout 5 \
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
        echo "UNKNOWN - EWS ${hote} : HTTP ${code_http} sur ${chemin}"
        exit $STATE_UNKNOWN
    fi
    printf -v "$2" '%s' "$reponse"
}

afficher_aide() {
    echo "Usage : $(basename "$0") -H <ip> -m <evenements|travaux> [-f <heures>] [-x <regex>] [-d <répertoire>] [-t <timeout>]"
    echo ""
    echo "  -H  Adresse IP de l'imprimante (obligatoire)"
    echo "  -m  Mode : evenements (journal système) ou travaux (impressions, copies, numérisations) (obligatoire)"
    echo "  -f  Fenêtre d'analyse en heures (défaut: 24)"
    echo "  -x  Expression régulière des codes d'événement ignorés (défaut: '^F0\\.03\\.09\\.' = cloud HP ; '' = aucun)"
    echo "  -d  Répertoire du cache du jeton d'accès (défaut: /var/tmp)"
    echo "  -t  Timeout de chaque appel HTTPS en secondes (défaut: 15)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Prérequis : $CREDS_FILE contenant UTILISATEUR_EWS et MOT_DE_PASSE_EWS (compte administrateur EWS)"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Aucune erreur / aucun travail en échec sur la fenêtre"
    echo "  1 = WARNING  evenements : au moins une erreur / travaux : au moins un travail en échec"
    echo "  2 = CRITICAL evenements : au moins un événement critique"
    echo "  3 = UNKNOWN  EWS injoignable, authentification refusée, réponse inattendue"
    exit 0
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
hote=""
mode=""
fenetre_h=24
exclusion='^F0\.03\.09\.'
repertoire_etat="/var/tmp"
timeout_api=15

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "H:m:f:x:d:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        f) fenetre_h="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        d) repertoire_etat="$OPTARG" ;;
        t) timeout_api="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $STATE_UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse IP de l'imprimante manquante (-H)"; exit $STATE_UNKNOWN; }
[[ "$mode" == "evenements" || "$mode" == "travaux" ]] || { echo "UNKNOWN - Mode invalide (-m evenements|travaux)"; exit $STATE_UNKNOWN; }
[[ "$fenetre_h" =~ ^[0-9]+$ ]] && (( fenetre_h > 0 )) || { echo "UNKNOWN - Fenêtre -f non entière ou nulle"; exit $STATE_UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"; exit $STATE_UNKNOWN; }

[[ -r "$CREDS_FILE" ]] || { echo "UNKNOWN - Fichier credentials EWS illisible : $CREDS_FILE"; exit $STATE_UNKNOWN; }
source "$CREDS_FILE"
if [[ -z "${UTILISATEUR_EWS:-}" || -z "${MOT_DE_PASSE_EWS:-}" ]]; then
    echo "UNKNOWN - Variables UTILISATEUR_EWS ou MOT_DE_PASSE_EWS absentes dans $CREDS_FILE"
    exit $STATE_UNKNOWN
fi

maintenant=$(date +%s)
debut=$(( maintenant - fenetre_h * 3600 ))

obtenir_jeton
appeler_cdm /cdm/diagnostic/v1/systemEvents json_evenements
jq -e '.events | type == "array"' <<< "$json_evenements" &>/dev/null \
    || { echo "UNKNOWN - Journal système illisible (/cdm/diagnostic/v1/systemEvents)"; exit $STATE_UNKNOWN; }

# ── Mode evenements ────────────────────────────────────────────────────────
if [[ "$mode" == "evenements" ]]; then
    appeler_cdm /cdm/firmwareUpdate/v2/updateStatus json_maj

    # Une ligne par événement retenu : sévérité<US>horodatage<US>code<US>détail.
    # TZ=UTC car jq 1.6 décale fromdateiso8601 d'une heure en été ; « ; » et
    # « | » du détail sont remplacés (séparateurs Centreon).
    retenus=$(TZ=UTC jq -r --argjson debut "$debut" --argjson marge "$MARGE_MAJ" --arg exclusion "$exclusion" \
        --argjson maj "$json_maj" '
        def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // 0;
        ($maj.downloadStartTime // "" | epoch) as $maj_debut |
        (($maj.lastUpdateTimeStamp // "" | epoch) + $marge) as $maj_fin |
        .events[]
        | select(.severity == "error" or .severity == "critical")
        | (.timeStamp | epoch) as $t
        | select($t >= $debut)
        | select(($maj_debut > 0 and $t >= $maj_debut and $t <= $maj_fin) | not)
        | select($exclusion == "" or (.eventCode // "" | test($exclusion) | not))
        | ([.eventData[]? | select(.key == "eventMessage" or .key == "message") | .value] | first // "") as $detail
        | [.severity, .timeStamp, .eventCode, ($detail | gsub("[;|]"; "/"))]
        | join("\u001f")' <<< "$json_evenements" 2>/dev/null) \
        || { echo "UNKNOWN - Journal système dans un format inattendu"; exit $STATE_UNKNOWN; }

    nb_critiques=0
    nb_erreurs=0
    declare -A vus=()
    lignes=()
    while IFS=$'\x1f' read -r severite horodatage code detail; do
        [[ -z "$severite" ]] && continue
        # Le même code émis plusieurs fois dans la même seconde ne compte qu'une fois.
        cle="${horodatage}${code}"
        [[ -n "${vus[$cle]:-}" ]] && continue
        vus[$cle]=1
        if [[ "$severite" == "critical" ]]; then (( nb_critiques++ )); else (( nb_erreurs++ )); fi
        heure=$(date -d "$horodatage" '+%d/%m %H:%M' 2>/dev/null || echo "$horodatage")
        marque=""
        [[ "$severite" == "critical" ]] && marque=" [critique]"
        lignes+=("${heure} ${code}${detail:+ (${detail})}${marque}")
    done <<< "$retenus"

    perf="'erreurs'=${nb_erreurs};1;;0 'critiques'=${nb_critiques};;1;0"
    if (( nb_critiques + nb_erreurs == 0 )); then
        echo "OK - Aucune erreur au journal de l'imprimante sur ${fenetre_h} h | ${perf}"
        exit $STATE_OK
    fi
    libelle="WARNING"; code_retour=$STATE_WARNING
    (( nb_critiques > 0 )) && { libelle="CRITICAL"; code_retour=$STATE_CRITICAL; }
    resume="${nb_erreurs} erreur(s)"
    (( nb_critiques > 0 )) && resume="${nb_critiques} critique(s) / ${resume}"
    echo "${libelle} - ${resume} au journal de l'imprimante sur ${fenetre_h} h : ${lignes[0]}$( (( ${#lignes[@]} > 1 )) && echo " / ...") | ${perf}"
    printf '%s\n' "${lignes[@]}"
    exit $code_retour
fi

# ── Mode travaux ───────────────────────────────────────────────────────────
appeler_cdm /cdm/jobManagement/v1/history json_travaux
jq -e '.jobList | type == "array"' <<< "$json_travaux" &>/dev/null \
    || { echo "UNKNOWN - Historique des travaux illisible (/cdm/jobManagement/v1/history)"; exit $STATE_UNKNOWN; }

# Identifiants des travaux cités par un événement d'erreur ({…} retirées).
travaux_en_erreur=$(jq -c '[.events[] | select(.severity == "error" or .severity == "critical")
    | .eventData[]? | select(.key == "jobID") | .value | gsub("[{}]"; "")] | unique' <<< "$json_evenements" 2>/dev/null)
[[ -z "$travaux_en_erreur" ]] && travaux_en_erreur='[]'

# Une ligne par travail de la fenêtre : statut<US>horodatage<US>type<US>cause,
# statut = echec | annule | ok.
bilan=$(TZ=UTC jq -r --argjson debut "$debut" --argjson en_erreur "$travaux_en_erreur" --argjson evts "$json_evenements" '
    def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // 0;
    .jobList[]
    | select((.completionTime // .startTime // "" | epoch) >= $debut)
    | .jobId as $id
    | ([$evts.events[] | select(any(.eventData[]?; .key == "jobID" and (.value | gsub("[{}]"; "")) == $id))
        | (.eventCode + ([.eventData[]? | select(.key == "eventMessage") | " " + .value] | first // ""))] | first // "") as $cause
    | (if .completionState == "success" then "ok"
       elif .completionState == "cancelled" and ($en_erreur | index($id) | not) then "annule"
       else "echec" end) as $statut
    | [$statut, (.completionTime // .startTime), .jobType, ($cause | gsub("[;|]"; "/"))]
    | join("\u001f")' <<< "$json_travaux" 2>/dev/null) \
    || { echo "UNKNOWN - Historique des travaux dans un format inattendu"; exit $STATE_UNKNOWN; }

nb_total=0
nb_echecs=0
nb_annules=0
lignes=()
while IFS=$'\x1f' read -r statut horodatage type_travail cause; do
    [[ -z "$statut" ]] && continue
    (( nb_total++ ))
    case "$statut" in
        annule) (( nb_annules++ )); continue ;;
        ok) continue ;;
    esac
    (( nb_echecs++ ))
    case "$type_travail" in
        print)             libelle_type="impression" ;;
        copy)              libelle_type="copie" ;;
        scanNetworkFolder) libelle_type="numérisation vers dossier réseau" ;;
        scanEmail)         libelle_type="numérisation vers e-mail" ;;
        scan*)             libelle_type="numérisation (${type_travail})" ;;
        fax*)              libelle_type="fax (${type_travail})" ;;
        *)                 libelle_type="$type_travail" ;;
    esac
    heure=$(date -d "$horodatage" '+%d/%m %H:%M' 2>/dev/null || echo "$horodatage")
    lignes+=("${heure} ${libelle_type}${cause:+ (${cause})}")
done <<< "$bilan"

perf="'travaux'=${nb_total};;;0 'echecs'=${nb_echecs};1;;0 'annules'=${nb_annules};;;0"
if (( nb_echecs == 0 )); then
    complement=""
    (( nb_annules > 0 )) && complement=" (${nb_annules} annulé(s) sans erreur)"
    echo "OK - ${nb_total} travail(aux) sur ${fenetre_h} h, aucun en échec${complement} | ${perf}"
    exit $STATE_OK
fi
echo "WARNING - ${nb_echecs} travail(aux) en échec sur ${fenetre_h} h : ${lignes[0]}$( (( ${#lignes[@]} > 1 )) && echo " / ...") | ${perf}"
printf '%s\n' "${lignes[@]}"
exit $STATE_WARNING
