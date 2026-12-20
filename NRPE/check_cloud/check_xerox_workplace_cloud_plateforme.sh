#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_xerox_workplace_cloud_plateforme.sh
# Description : Surveille l'état de la plateforme Xerox Workplace Cloud (XWC)
#               chez Xerox, pour distinguer une panne côté Xerox d'une liaison
#               coupée côté client (check_xerox_workplace_cloud.sh).
#               Lit l'API publique, sans authentification, derrière le site
#               xwchealth.services.xerox.com : Xerox y rejoue en continu, par
#               région, des tests de bout en bout (badge, libération des
#               impressions, applications…). CRITICAL si un test de la région
#               n'est pas « Online », WARNING si les mesures ne sont plus
#               rafraîchies (Xerox rejoue ses tests toutes les ~3 min).
#               Seul « Online » a été observé : toute autre valeur est un
#               défaut, WARNING si elle évoque une dégradation, CRITICAL sinon.
# Date        : 2026-11-25
# Version     : 1.0
# Usage       : ./check_xerox_workplace_cloud_plateforme.sh [-r <région>] [-w <minutes>] [-c <minutes>] [-t <timeout>] [-u <url>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Région Union européenne (défaut) :
#   ./check_xerox_workplace_cloud_plateforme.sh
#
#   Région Royaume-Uni :
#   ./check_xerox_workplace_cloud_plateforme.sh -r UK
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_xerox_workplace_cloud_plateforme.sh
#
# =============================================================================

export LC_ALL=C

readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3

# ── Fonctions ──────────────────────────────────────────────────────────────

# Affiche l'aide.
usage() {
    echo "Usage : $(basename "$0") [-r <région>] [-w <minutes>] [-c <minutes>] [-t <timeout>] [-u <url>]"
    echo "  -r  région : EU, UK ou US, ou nom complet publié par Xerox (défaut : EU)"
    echo "  -w  minutes sans rafraîchissement des mesures avant WARNING (défaut : 15)"
    echo "  -c  minutes sans rafraîchissement des mesures avant CRITICAL (défaut : 60)"
    echo "  -t  timeout HTTP en secondes (défaut : 15)"
    echo "  -u  URL de l'API (défaut : https://xwchealth.services.xerox.com/api/systemhealth)"
}

# Traduit un code de sortie curl en message explicite (voir curl(1), EXIT CODES).
traduire_erreur_curl() {
    case $1 in
        6)  echo "résolution DNS impossible" ;;
        7)  echo "connexion impossible" ;;
        22) echo "erreur HTTP renvoyée par le serveur" ;;
        28) echo "timeout, aucune réponse dans le délai imparti" ;;
        35) echo "échec de négociation SSL/TLS" ;;
        52) echo "réponse vide du serveur" ;;
        56) echo "réception réseau échouée" ;;
        60) echo "certificat du serveur non vérifiable" ;;
        *)  echo "erreur curl $1 (voir man curl, EXIT CODES)" ;;
    esac
}

# Formate une durée en secondes : « 2 h 05 » ou « 12 min ».
formater_duree() {
    local s=$1
    (( s < 0 )) && s=0
    if (( s >= 3600 )); then
        printf '%d h %02d' $(( s / 3600 )) $(( s % 3600 / 60 ))
    else
        printf '%d min' $(( s / 60 ))
    fi
}

# ── Paramètres ─────────────────────────────────────────────────────────────

region="EU"
seuil_warning=15
seuil_critical=60
timeout=15
url="https://xwchealth.services.xerox.com/api/systemhealth"

while getopts ":r:w:c:t:u:h" opt; do
    case $opt in
        r) region="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="$OPTARG" ;;
        u) url="$OPTARG" ;;
        h) usage; exit $STATE_UNKNOWN ;;
        :) echo "UNKNOWN - Valeur manquante pour -${OPTARG}"; exit $STATE_UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $STATE_UNKNOWN; }

for v in "$seuil_warning" "$seuil_critical" "$timeout"; do
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur numérique entière attendue : '$v'"; exit $STATE_UNKNOWN; }
done
(( seuil_warning <= seuil_critical )) || { echo "UNKNOWN - Le seuil warning (-w) doit être inférieur ou égal au critical (-c)"; exit $STATE_UNKNOWN; }
for c in curl jq; do
    command -v "$c" >/dev/null 2>&1 || { echo "UNKNOWN - Commande ${c} introuvable sur ce poller"; exit $STATE_UNKNOWN; }
done

# Les codes courts désignent le libellé publié entre parenthèses : « European Union (EU) »
case "${region^^}" in
    EU|UK|US) filtre_region="(${region^^})" ;;
    *)        filtre_region="$region" ;;
esac

# ── Lecture de l'API ───────────────────────────────────────────────────────

json=$(curl -fsS --max-time "$timeout" -H 'Accept: application/json' "$url" 2>/dev/null)
code=$?
(( code != 0 )) && { echo "UNKNOWN - API Xerox injoignable (${url}) : $(traduire_erreur_curl "$code")"; exit $STATE_UNKNOWN; }

# Le site est derrière l'anti-robot Imperva : une page HTML à la place du JSON signe un blocage
if ! jq -e 'type == "array"' <<< "$json" >/dev/null 2>&1; then
    echo "UNKNOWN - Réponse de l'API Xerox non exploitable (pas de JSON : blocage anti-robot Imperva ?) : $(head -c 120 <<< "$json" | tr -s '\n\r\t' ' ')"
    exit $STATE_UNKNOWN
fi

# Une ligne par test : nom 0x1f état 0x1f epoch de la mesure (fraction de seconde retirée pour jq)
lignes=$(TZ=UTC jq -r --arg r "$filtre_region" '
    .[] | select(.regionName | ascii_downcase | contains($r | ascii_downcase))
    | .workflows[]
    | [ .name, (.statusText // "?"),
        ((.lastUpdatedDateTime // "") | sub("\\.[0-9]+Z$"; "Z") | (try fromdateiso8601 catch 0) | tostring) ]
    | join("\u001f")' <<< "$json" 2>/dev/null)

nom_region=$(jq -r --arg r "$filtre_region" 'first(.[] | select(.regionName | ascii_downcase | contains($r | ascii_downcase)) | .regionName) // empty' <<< "$json" 2>/dev/null)
if [[ -z "$nom_region" || -z "$lignes" ]]; then
    echo "UNKNOWN - Région « ${region} » absente de l'API Xerox (régions publiées : $(jq -r '[.[].regionName] | join(", ")' <<< "$json" 2>/dev/null))"
    exit $STATE_UNKNOWN
fi

# ── Évaluation ─────────────────────────────────────────────────────────────

maintenant=$(date +%s)
total=0 online=0 plus_ancienne=0
en_panne=() degrades=()
while IFS=$'\x1f' read -r nom etat epoch; do
    [[ -z "$nom" ]] && continue
    (( total++ ))
    if [[ "$etat" == "Online" ]]; then
        (( online++ ))
    elif [[ "${etat,,}" =~ degrad|warn|partial|slow|maint ]]; then
        degrades+=("${nom} : ${etat}")
    else
        en_panne+=("${nom} : ${etat}")
    fi
    if [[ "$epoch" =~ ^[0-9]+$ ]] && (( epoch > 0 )); then
        age=$(( maintenant - epoch ))
        (( age > plus_ancienne )) && plus_ancienne=$age
    else
        plus_ancienne=$(( seuil_critical * 60 ))
    fi
done <<< "$lignes"

code_retour=$STATE_OK
problemes=()
if (( ${#en_panne[@]} > 0 )); then
    problemes+=("$(IFS=,; echo "${en_panne[*]}" | sed 's/,/, /g')")
    code_retour=$STATE_CRITICAL
fi
if (( ${#degrades[@]} > 0 )); then
    problemes+=("$(IFS=,; echo "${degrades[*]}" | sed 's/,/, /g')")
    (( code_retour < STATE_WARNING )) && code_retour=$STATE_WARNING
fi
if (( plus_ancienne >= seuil_critical * 60 )); then
    problemes+=("mesures Xerox non rafraîchies depuis $(formater_duree "$plus_ancienne")")
    code_retour=$STATE_CRITICAL
elif (( plus_ancienne >= seuil_warning * 60 )); then
    problemes+=("mesures Xerox non rafraîchies depuis $(formater_duree "$plus_ancienne")")
    (( code_retour < STATE_WARNING )) && code_retour=$STATE_WARNING
fi

details="${nom_region} : ${online}/${total} tests Online / mesure la plus ancienne il y a $(formater_duree "$plus_ancienne")"
perfdata="'tests_online'=${online};;;0;${total} 'tests_en_defaut'=$(( total - online ));;1;0;${total} 'anciennete_mesures'=$(( plus_ancienne / 60 ))min;${seuil_warning};${seuil_critical};0"

case $code_retour in
    "$STATE_OK")       echo "OK - Plateforme Xerox Workplace Cloud opérationnelle / ${details} | ${perfdata}" ;;
    "$STATE_WARNING")  echo "WARNING - $(IFS='/'; echo "${problemes[*]}" | sed 's|/| / |g') / ${details} | ${perfdata}" ;;
    "$STATE_CRITICAL") echo "CRITICAL - $(IFS='/'; echo "${problemes[*]}" | sed 's|/| / |g') / ${details} | ${perfdata}" ;;
esac
exit $code_retour
