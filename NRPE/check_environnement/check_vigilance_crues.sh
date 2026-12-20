#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vigilance_crues.sh
# Description : Couleur de vigilance crues d'un tronçon Vigicrues (flux
#               national InfoVigiCru.geojson, public, sans clé) :
#               vert → OK, jaune → WARNING, orange et rouge → CRITICAL.
#               La carte est produite au moins deux fois par jour (10 h et
#               16 h) : une carte de plus de 26 h est signalée UNKNOWN, la
#               couleur affichée n'étant plus garantie.
# Date        : 2026-10-09
# Version     : 1.3
# Usage       : ./check_vigilance_crues.sh -T <code_troncon> [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Laïta (Quimperlé) :
#   ./check_vigilance_crues.sh -T BT4
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_vigilance_crues.sh -T "$_SERVICETRONCON$"
#   (macros du service et de l'hôte, un champ vide = valeur par défaut)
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
readonly FLUX="https://www.vigicrues.gouv.fr/services/InfoVigiCru.geojson"
readonly AGE_CARTE_MAX=93600

afficher_aide() {
    echo "Usage : $(basename "$0") -T <code_troncon> [-t <timeout>]"
    echo ""
    echo "  -T  Code du tronçon Vigicrues, ex. BT4 pour la Laïta (obligatoire)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 30)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

troncon=""
timeout=30

while getopts "T:t:h" opt; do
    case $opt in
        T) troncon="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$troncon" ]] && { echo "UNKNOWN - Code de tronçon manquant (-T)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

json=$(curl -sL --max-time "$timeout" "$FLUX" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - Flux Vigicrues injoignable (curl exit ${code})"; exit $UNKNOWN; }

# Les géométries pèsent l'essentiel des 2 Mo : seules les propriétés sont lues
resultat=$(jq -r --arg t "$troncon" '
    .DtHrInfoVigiCru as $date |
    [.features[].properties | select(.CdEntCru == $t)][0] as $p |
    if $p == null then "ABSENT\u001f\($date)"
    else "\($p.NivInfViCr)\u001f\($date)\u001f\($p.lbentcru)" end
' <<< "$json" 2>/dev/null)
[[ -z "$resultat" ]] && { echo "UNKNOWN - Flux Vigicrues illisible (JSON invalide)"; exit $UNKNOWN; }
IFS=$'\x1f' read -r niveau date_carte nom <<< "$resultat"

[[ "$niveau" == "ABSENT" ]] && { echo "UNKNOWN - Tronçon ${troncon} absent de la carte de vigilance"; exit $UNKNOWN; }

age_carte=$(( $(date +%s) - $(date -d "$date_carte" +%s 2>/dev/null || echo 0) ))
date_locale=$(date -d "$date_carte" '+%d/%m %Hh%M' 2>/dev/null)
perfdata="'niveau_vigilance'=${niveau};2;3;1;4"

if (( age_carte > AGE_CARTE_MAX )); then
    echo "UNKNOWN - ${nom} (${troncon}) : carte de vigilance du ${date_locale:-?}, non renouvelée depuis $(( age_carte / 3600 )) h | ${perfdata}"
    exit $UNKNOWN
fi

case $niveau in
    1) echo "OK - ${nom} (${troncon}) : vigilance verte, carte du ${date_locale} | ${perfdata}"; exit $OK ;;
    2) echo "WARNING - ${nom} (${troncon}) : vigilance JAUNE (risque de crue génératrice de débordements), carte du ${date_locale} | ${perfdata}"; exit $WARNING ;;
    3) echo "CRITICAL - ${nom} (${troncon}) : vigilance ORANGE (crue importante), carte du ${date_locale} | ${perfdata}"; exit $CRITICAL ;;
    4) echo "CRITICAL - ${nom} (${troncon}) : vigilance ROUGE (crue majeure), carte du ${date_locale} | ${perfdata}"; exit $CRITICAL ;;
    *) echo "UNKNOWN - ${nom} (${troncon}) : niveau de vigilance inconnu « ${niveau} », carte du ${date_locale}"; exit $UNKNOWN ;;
esac
