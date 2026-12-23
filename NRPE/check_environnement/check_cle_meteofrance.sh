#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cle_meteofrance.sh
# Description : Validité de la clé d'API Météo-France utilisée par les
#               sondes (MF_CLE dans /etc/centreon/meteofrance_credentials.conf) :
#               date d'expiration lue dans la clé elle-même (un JWT, sans
#               jamais l'afficher), puis appel réel d'une API (révocation,
#               abonnement retiré). En alerte, la sortie donne l'adresse du
#               portail, l'identifiant du compte (propriétaire inscrit dans
#               la clé) et la marche à suivre pour la remplacer.
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_cle_meteofrance.sh [-w <jours>] [-c <jours>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Alerte 90 jours avant l'expiration, critique 30 jours avant :
#   ./check_cle_meteofrance.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cle_meteofrance.sh -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
#   (macros du service, un champ vide = valeur par défaut)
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
readonly CREDENTIALS="/etc/centreon/meteofrance_credentials.conf"
readonly PORTAIL="https://portail-api.meteofrance.fr/web/fr/"
readonly TEST="https://public-api.meteofrance.fr/public/DPVigilance/v1/cartevigilance/encours"
export LC_ALL=C

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    echo "Usage : $(basename "$0") [-w <jours>] [-c <jours>] [-t <timeout>]"
    echo ""
    echo "  -w  WARNING à moins de ce nombre de jours avant l'expiration (défaut: 90)"
    echo "  -c  CRITICAL à moins de ce nombre de jours (défaut: 30)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

seuil_warning=90
seuil_critical=30
timeout=20

while getopts "w:c:t:h" opt; do
    case $opt in
        w) seuil_warning="${OPTARG:-$seuil_warning}" ;;
        c) seuil_critical="${OPTARG:-$seuil_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$seuil_warning" =~ ^[0-9]+$ && "$seuil_critical" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Seuils invalides (nombre de jours)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

procedure="portail ${PORTAIL} , identifiant %s (pas l'adresse mail, refusée par le portail) : Mes API → Générer token → API Keys (durée max), puis remplacer MF_CLE dans ${CREDENTIALS} (root:centreon-engine 640)"
[[ -r "$CREDENTIALS" ]] || { echo "CRITICAL - ${CREDENTIALS} illisible ou absent / $(printf "$procedure" "du compte Météo-France")"; exit $CRITICAL; }
cle=$(sed -n 's/^MF_CLE=//p' "$CREDENTIALS")
[[ -n "$cle" ]] || { echo "CRITICAL - MF_CLE absente de ${CREDENTIALS} / $(printf "$procedure" "du compte Météo-France")"; exit $CRITICAL; }

# Charge utile du JWT : base64url, remplissage à compléter
charge=$(cut -d. -f2 <<< "$cle" | tr '_-' '/+')
while (( ${#charge} % 4 )); do charge+="="; done
# expiration<US>propriétaire<US>application<US>API souscrites
IFS=$'\x1f' read -r expiration proprietaire application apis <<< "$(base64 -d <<< "$charge" 2>/dev/null \
    | jq -r '[(.exp // ""), (.application.owner // ""), (.application.name // ""), ([.subscribedAPIs[]?.name] | join(", "))] | map(tostring) | join("\u001f")' 2>/dev/null)"
[[ -n "$proprietaire" ]] || proprietaire="du compte Météo-France"
aide=$(printf "$procedure" "$proprietaire")
[[ "$expiration" =~ ^[0-9]+$ ]] || { echo "CRITICAL - Clé Météo-France illisible (pas un JWT) / ${aide}"; exit $CRITICAL; }

jours=$(( (expiration - $(date +%s)) / 86400 ))
date_exp=$(date -d "@${expiration}" +%d/%m/%Y)

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$timeout" --config <(option_curl header "apikey: ${cle}") "$TEST" 2>/dev/null)
case $code in
    200) acces="acceptée par l'API (Vigilance)" ;;
    401|403) echo "CRITICAL - Clé Météo-France REFUSÉE (HTTP ${code} : révoquée, expirée ou abonnement retiré), expiration prévue le ${date_exp} / ${aide} | 'jours_restants'=${jours}d;${seuil_warning}:;${seuil_critical}:;;"; exit $CRITICAL ;;
    000) acces="non vérifiée (API injoignable)" ;;
    *) acces="non vérifiée (HTTP ${code})" ;;
esac

etat=$OK
(( jours < seuil_warning )) && etat=$WARNING
(( jours < seuil_critical )) && etat=$CRITICAL
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
if (( jours < 0 )); then
    texte="Clé Météo-France EXPIRÉE depuis le ${date_exp}"
else
    texte="Clé Météo-France valable jusqu'au ${date_exp} (${jours} jours), ${acces}"
fi
(( etat != OK )) && texte+=" / à renouveler : ${aide}"
echo "${l} - ${texte} | 'jours_restants'=${jours}d;${seuil_warning}:;${seuil_critical}:;;"
echo "Compte ${proprietaire}, application ${application} ; API souscrites : ${apis}"
echo "Renouvellement : ${aide}"
exit "$etat"
