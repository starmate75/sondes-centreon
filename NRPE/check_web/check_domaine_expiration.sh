#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_domaine_expiration.sh
# Description : Vérifie la date d'expiration et le statut d'un nom de domaine
#               par RDAP (successeur JSON de whois, aucun outil à installer).
#               Le serveur RDAP de l'extension est trouvé dans l'annuaire
#               officiel de l'IANA (data.iana.org/rdap/dns.json). Un statut
#               de suspension ou de suppression (client hold, server hold,
#               redemption period, pending delete) est CRITICAL quelle que
#               soit la date : le domaine ne résout plus, ou va disparaître.
# Date        : 2026-10-09
# Version     : 1.1
# Usage       : ./check_domaine_expiration.sh -d <domaine> [-w <jours>] [-c <jours>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (60 j / 30 j) :
#   ./check_domaine_expiration.sh -d exemple.fr
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_domaine_expiration.sh -d $ARG1$ -w $ARG2$ -c $ARG3$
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
readonly ANNUAIRE_IANA="https://data.iana.org/rdap/dns.json"

afficher_aide() {
    echo "Usage : $(basename "$0") -d <domaine> [-w <jours>] [-c <jours>] [-t <timeout>]"
    echo ""
    echo "  -d  Nom de domaine à vérifier, ex. exemple.fr (obligatoire)"
    echo "  -w  Seuil WARNING en jours avant expiration (défaut: 60)"
    echo "  -c  Seuil CRITICAL en jours avant expiration (défaut: 30)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 15)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Domaine actif, expiration au-delà de -w jours"
    echo "  1 = WARNING  Expiration dans moins de -w jours"
    echo "  2 = CRITICAL Expiration dans moins de -c jours, ou domaine suspendu / en suppression"
    echo "  3 = UNKNOWN  Annuaire IANA ou serveur RDAP injoignable, domaine introuvable"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
domaine=""
seuil_warning=60
seuil_critique=30
timeout_http=15

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "d:w:c:t:h" opt; do
    case $opt in
        d) domaine="${OPTARG,,}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        t) timeout_http="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérifications ──────────────────────────────────────────────────────────
[[ -z "$domaine" ]] && { echo "UNKNOWN - Domaine manquant (-d)"; exit $UNKNOWN; }
[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critique" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuils -w/-c non entiers"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise mais absente"; exit $UNKNOWN; }

# ── Serveur RDAP de l'extension (annuaire IANA) ───────────────────────────
extension="${domaine##*.}"
annuaire=$(curl -s --max-time "$timeout_http" "$ANNUAIRE_IANA" 2>/dev/null)
serveur=$(jq -r --arg ext "$extension" '[.services[] | select(.[0] | index($ext)) | .[1][0]] | first // empty' <<< "$annuaire" 2>/dev/null)
if [[ -z "$serveur" ]]; then
    echo "UNKNOWN - Aucun serveur RDAP trouvé pour .${extension} (annuaire IANA injoignable ou extension sans RDAP)"
    exit $UNKNOWN
fi

# ── Interrogation RDAP ─────────────────────────────────────────────────────
reponse=$(curl -s --max-time "$timeout_http" -H "Accept: application/rdap+json" "${serveur%/}/domain/${domaine}" 2>/dev/null)
if ! jq -e '.objectClassName == "domain"' <<< "$reponse" &>/dev/null; then
    erreur=$(jq -r '.title // .description[0]? // empty' <<< "$reponse" 2>/dev/null)
    echo "UNKNOWN - Domaine ${domaine} introuvable sur ${serveur}${erreur:+ (${erreur})}"
    exit $UNKNOWN
fi

# Champs séparés par 0x1f : date d'expiration<US>statuts<US>bureau d'enregistrement
IFS=$'\x1f' read -r expiration statuts registrar <<< "$(jq -r '[
    ([.events[]? | select(.eventAction == "expiration") | .eventDate] | first // ""),
    ((.status // []) | join(", ")),
    ([.entities[]? | select(.roles | index("registrar")) | .vcardArray[1][]? | select(.[0] == "fn") | .[3]] | first // "?")
  ] | join("\u001f")' <<< "$reponse")"

if [[ -z "$expiration" ]]; then
    echo "UNKNOWN - Date d'expiration absente de la réponse RDAP pour ${domaine} (statut : ${statuts:-?})"
    exit $UNKNOWN
fi

jours=$(( ( $(date -d "$expiration" +%s) - $(date +%s) ) / 86400 ))
date_fr=$(date -d "$expiration" '+%d/%m/%Y')
perfdata="'jours_restants'=${jours};${seuil_warning};${seuil_critique};0"
message="${domaine} expire le ${date_fr} (dans ${jours} j), statut ${statuts:-?}, chez ${registrar}"

if [[ "${statuts,,}" =~ (client\ hold|server\ hold|redemption\ period|pending\ delete) ]]; then
    echo "CRITICAL - Domaine suspendu ou en suppression : ${message} | ${perfdata}"
    exit $CRITICAL
elif (( jours <= seuil_critique )); then
    echo "CRITICAL - ${message} | ${perfdata}"
    exit $CRITICAL
elif (( jours <= seuil_warning )); then
    echo "WARNING - ${message} | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${message} | ${perfdata}"
exit $OK
