#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_radon.sh
# Description : Potentiel radon d'une commune d'après l'API Géorisques (sans
#               clé), cartographie IRSN/ASNR : catégorie 1 (faible),
#               2 (faible avec facteurs aggravants), 3 (significatif).
#               Donnée réglementaire qui ne change presque jamais : par
#               défaut sonde d'information (toujours OK) ; -w et -c fixent
#               la catégorie qui déclenche une alerte.
# Date        : 2026-10-09
# Version     : 1.1
# Usage       : ./check_radon.sh -i <code_insee> [-w <categorie>] [-c <categorie>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé :
#   ./check_radon.sh -i 29233
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_radon.sh -i "$_HOSTINSEE$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://georisques.gouv.fr/api/v1/radon"

afficher_aide() {
    echo "Usage : $(basename "$0") -i <code_insee> [-w <categorie>] [-c <categorie>] [-t <timeout>]"
    echo ""
    echo "  -i  Code INSEE de la commune (obligatoire)"
    echo "  -w  Catégorie (1 à 3) à partir de laquelle WARNING (défaut: aucune)"
    echo "  -c  Catégorie (1 à 3) à partir de laquelle CRITICAL (défaut: aucune)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

insee=""
seuil_warning=""
seuil_critical=""
timeout=20

while getopts "i:w:c:t:h" opt; do
    case $opt in
        i) insee="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$insee" =~ ^[0-9][0-9AB][0-9]{3}$ ]] || { echo "UNKNOWN - Code INSEE manquant ou invalide (-i)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

json=$(curl -s --max-time "$timeout" "${API}?code_insee=${insee}" 2>/dev/null)
code=$?
[[ $code -ne 0 || -z "$json" ]] && { echo "UNKNOWN - API Géorisques injoignable (curl exit ${code})"; exit $UNKNOWN; }
IFS=$'\x1f' read -r categorie commune <<< "$(jq -r '.data[0] // empty | [.classe_potentiel, .libelle_commune] | join("\u001f")' <<< "$json" 2>/dev/null)"
[[ "$categorie" =~ ^[1-3]$ ]] || { echo "UNKNOWN - Potentiel radon introuvable pour la commune ${insee}"; exit $UNKNOWN; }

case $categorie in
    1) sens="potentiel faible" ;;
    2) sens="potentiel faible, mais des facteurs géologiques (failles, mines) peuvent faciliter la remontée du radon" ;;
    3) sens="potentiel significatif : concentrations élevées possibles dans les bâtiments, mesure conseillée (dosimètre), aérer et ventiler" ;;
esac
etat=$OK
[[ -n "$seuil_warning" ]] && (( categorie >= seuil_warning )) && etat=$WARNING
[[ -n "$seuil_critical" ]] && (( categorie >= seuil_critical )) && etat=$CRITICAL
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
commune=${commune,,}
echo "${l} - Radon à ${commune^} : catégorie ${categorie}/3, ${sens} | 'categorie_radon'=${categorie};${seuil_warning};${seuil_critical};1;3"
exit "$etat"
