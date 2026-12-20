#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_hauteur_eau.sh
# Description : Hauteur d'eau d'une station hydrométrique Vigicrues (API
#               publique sans clé), comparée à ses crues historiques.
#               Sans -w/-c, les seuils sont tirés de la plus petite crue
#               historique de la station : WARNING à 70 %, CRITICAL à 90 %.
#               Pas de contrôle de vitesse de montée : en aval, la marée fait
#               varier le niveau de plus de 2 m en 6 h (Ellé à Quimperlé).
#               Mesure de plus de 3 h = station muette → UNKNOWN. Hub'Eau sert
#               les mêmes mesures mais répond en 10 à 35 s, contre 0,2 s ici.
# Date        : 2026-10-09
# Version     : 1.3
# Usage       : ./check_hauteur_eau.sh -s <code_station> [-w <m>] [-c <m>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ellé à Quimperlé, seuils tirés des crues historiques :
#   ./check_hauteur_eau.sh -s J490201002
#
#   Isole à Quimperlé, seuils imposés :
#   ./check_hauteur_eau.sh -s J481301001 -w 2 -c 2.8
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_hauteur_eau.sh -s "$_SERVICESTATION$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly VIGICRUES="https://www.vigicrues.gouv.fr/services"
readonly REP_CACHE="/var/tmp"
readonly AGE_CACHE_MAX=604800
readonly AGE_MESURE_MAX=10800
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -s <code_station> [-w <m>] [-c <m>] [-t <timeout>]"
    echo ""
    echo "  -s  Code de la station hydrométrique, ex. J490201002 (obligatoire)"
    echo "  -w  Seuil WARNING en mètres (défaut: 70 % de la plus petite crue historique)"
    echo "  -c  Seuil CRITICAL en mètres (défaut: 90 % de la plus petite crue historique)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Les crues historiques changent rarement : la fiche Vigicrues est mise en
# cache une semaine pour ne pas l'interroger à chaque contrôle.
lire_crues_historiques() {
    local cache="${REP_CACHE}/vigicrues_station_${station}.json" age reponse
    if [[ -s "$cache" ]]; then
        age=$(( $(date +%s) - $(stat -c %Y "$cache") ))
        (( age < AGE_CACHE_MAX )) && { cat "$cache"; return 0; }
    fi
    # Vigicrues fait précéder le JSON d'un commentaire HTML
    reponse=$(curl -sL --max-time "$timeout" "${VIGICRUES}/station.json?CdStationHydro=${station}" 2>/dev/null | sed '/^<!--/d')
    if jq -e '.VigilanceCrues' <<< "$reponse" &>/dev/null; then
        printf '%s\n' "$reponse" > "${cache}.$$" && mv -f "${cache}.$$" "$cache" 2>/dev/null
        printf '%s\n' "$reponse"
        return 0
    fi
    # Vigicrues injoignable : un cache périmé vaut mieux que pas de seuil
    [[ -s "$cache" ]] && { cat "$cache"; return 0; }
    return 1
}

station=""
seuil_warning=""
seuil_critical=""
timeout=20

while getopts "s:w:c:t:h" opt; do
    case $opt in
        s) station="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$station" ]] && { echo "UNKNOWN - Code de station manquant (-s)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

json=$(curl -sL --max-time "$timeout" "${VIGICRUES}/observations.json/index.php?CdStationHydro=${station}&GrdSerie=H&FormatDate=iso" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API Vigicrues injoignable (curl exit ${code})"; exit $UNKNOWN; }

mesure=$(sed '/^<!--/d' <<< "$json" | jq -r '.Serie.ObssHydro[-1] // empty | "\(.ResObsHydro)\u001f\(.DtObsHydro)"' 2>/dev/null)
[[ -z "$mesure" ]] && { echo "UNKNOWN - Aucune mesure de hauteur pour la station ${station}"; exit $UNKNOWN; }
IFS=$'\x1f' read -r hauteur_brute date_obs <<< "$mesure"

hauteur=$(awk -v v="$hauteur_brute" 'BEGIN { printf "%.2f", v }')
age_mesure=$(( $(date +%s) - $(date -d "$date_obs" +%s) ))
heure_locale=$(date -d "$date_obs" '+%d/%m %Hh%M')

fiche=$(lire_crues_historiques)
nom=$(jq -r '"\(.LbCoursEau) à \(.LbStationHydro)"' <<< "$fiche" 2>/dev/null)
[[ -z "$nom" || "$nom" == "null à null" ]] && nom="station ${station}"
crue_min=$(jq -r '[.VigilanceCrues.CruesHistoriques[]?.ValHauteur | numbers] | min // empty' <<< "$fiche" 2>/dev/null)
crue_max=$(jq -r '[.VigilanceCrues.CruesHistoriques[]?.ValHauteur | numbers] | max // empty' <<< "$fiche" 2>/dev/null)

if [[ -z "$seuil_warning" || -z "$seuil_critical" ]]; then
    [[ -z "$crue_min" ]] && { echo "UNKNOWN - ${nom} : ${hauteur} m, mais aucune crue historique connue pour calculer les seuils (préciser -w et -c)"; exit $UNKNOWN; }
    [[ -z "$seuil_warning" ]] && seuil_warning=$(awk -v v="$crue_min" 'BEGIN { printf "%.2f", v * 0.7 }')
    [[ -z "$seuil_critical" ]] && seuil_critical=$(awk -v v="$crue_min" 'BEGIN { printf "%.2f", v * 0.9 }')
fi

perfdata="'hauteur'=${hauteur}m;${seuil_warning};${seuil_critical}"
reference=""
[[ -n "$crue_min" ]] && reference=" (crues historiques de ${crue_min} à ${crue_max} m)"

if (( age_mesure > AGE_MESURE_MAX )); then
    echo "UNKNOWN - ${nom} : dernière mesure du ${heure_locale}, station muette depuis $(( age_mesure / 3600 )) h | ${perfdata}"
    exit $UNKNOWN
fi

etat=$(awk -v h="$hauteur" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { print (h >= c) ? 2 : (h >= w) ? 1 : 0 }')
case $etat in
    2) libelle="CRITICAL" ;;
    1) libelle="WARNING" ;;
    *) libelle="OK" ;;
esac
echo "${libelle} - ${nom} : ${hauteur} m le ${heure_locale} (seuils ${seuil_warning} / ${seuil_critical} m)${reference} | ${perfdata}"
exit "$etat"
