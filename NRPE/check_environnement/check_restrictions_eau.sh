#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_restrictions_eau.sh
# Description : Restrictions d'usage de l'eau (sécheresse) en vigueur dans
#               une commune, d'après les arrêtés préfectoraux publiés par
#               VigiEau (api.vigieau.gouv.fr, sans clé). Niveau le plus grave
#               des zones de la commune (eaux superficielles, souterraines,
#               eau potable) : vigilance → alerte → alerte renforcée →
#               crise. Par défaut alerte et alerte renforcée → WARNING,
#               crise → CRITICAL. Affiche la fin de validité de l'arrêté et
#               les usages réglementés pour le profil choisi. Un arrêté
#               dont la date de fin est passée est ignoré, VigiEau le
#               servant encore après son échéance.
# Date        : 2026-11-16
# Version     : 1.2
# Usage       : ./check_restrictions_eau.sh -i <code_insee> [-P <profil>] [-w <niveau>] [-c <niveau>] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Quimperlé, particulier :
#   ./check_restrictions_eau.sh -i 29233
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_restrictions_eau.sh -i "$_HOSTINSEE$" -P "$_SERVICEPROFIL$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly API="https://api.vigieau.gouv.fr/api/zones"
readonly NIVEAUX="vigilance alerte alerte_renforcee crise"

afficher_aide() {
    echo "Usage : $(basename "$0") -i <code_insee> [-P <profil>] [-w <niveau>] [-c <niveau>] [-t <timeout>]"
    echo ""
    echo "  -i  Code INSEE de la commune, ex. 29233 pour Quimperlé (obligatoire)"
    echo "  -P  Profil : particulier, entreprise, collectivite, exploitation (défaut: particulier)"
    echo "  -w  Niveau WARNING à partir duquel alerter : ${NIVEAUX} (défaut: alerte)"
    echo "  -c  Niveau CRITICAL (défaut: crise)"
    echo "  -t  Timeout de l'appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

# Rang d'un niveau de gravité (0 = aucune restriction)
rang() {
    case $1 in
        vigilance) echo 1 ;; alerte) echo 2 ;; alerte_renforcee) echo 3 ;; crise) echo 4 ;; *) echo 0 ;;
    esac
}

insee=""
profil="particulier"
niveau_warning="alerte"
niveau_critical="crise"
timeout=20

while getopts "i:P:w:c:t:h" opt; do
    case $opt in
        i) insee="$OPTARG" ;;
        P) profil="${OPTARG:-$profil}" ;;
        w) niveau_warning="${OPTARG:-$niveau_warning}" ;;
        c) niveau_critical="${OPTARG:-$niveau_critical}" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$insee" =~ ^[0-9][0-9AB][0-9]{3}$ ]] || { echo "UNKNOWN - Code INSEE manquant ou invalide (-i)"; exit $UNKNOWN; }
for n in "$niveau_warning" "$niveau_critical"; do
    (( $(rang "$n") > 0 )) || { echo "UNKNOWN - Niveau inconnu : ${n} (${NIVEAUX})"; exit $UNKNOWN; }
done
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

reponse=$(curl -s --max-time "$timeout" -w '\n%{http_code}' "${API}?commune=${insee}&profil=${profil}" 2>/dev/null)
code=$?
[[ $code -ne 0 ]] && { echo "UNKNOWN - API VigiEau injoignable (curl exit ${code})"; exit $UNKNOWN; }
code_http=${reponse##*$'\n'}
json=${reponse%$'\n'*}
perfdata_vide="'niveau'=0;$(rang "$niveau_warning");$(rang "$niveau_critical");0;4"
# Aucune zone en restriction : l'API répond 404 ou une liste vide
if [[ "$code_http" == "404" ]] || jq -e 'type == "array" and length == 0' <<< "$json" &>/dev/null; then
    echo "OK - Aucune restriction d'eau en vigueur dans la commune ${insee} | ${perfdata_vide}"
    exit $OK
fi
[[ "$code_http" != "200" ]] && { echo "UNKNOWN - API VigiEau : réponse HTTP ${code_http}"; exit $UNKNOWN; }
jq -e 'type == "array"' <<< "$json" &>/dev/null || { echo "UNKNOWN - Réponse VigiEau illisible"; exit $UNKNOWN; }

# VigiEau continue de servir un arrêté après sa date de fin
# (constaté le 16/11/2026 sur l'arrêté du 07/08 échu le 15/11) : la date de fin
# est inclusive et stockée à minuit UTC du jour français, d'où la comparaison
# sur les 10 premiers caractères
aujourdhui=$(date +%F)
expire=$(jq -r --arg j "$aujourdhui" '
    [.[] | .arrete.dateFinValidite // "" | .[0:10] | select(. != "" and . < $j)] | max // ""
' <<< "$json" 2>/dev/null)
json=$(jq -c --arg j "$aujourdhui" '
    [.[] | select((.arrete.dateFinValidite // "" | .[0:10]) as $f | $f == "" or $f >= $j)]
' <<< "$json" 2>/dev/null)
if jq -e 'length == 0' <<< "$json" &>/dev/null; then
    echo "OK - Aucune restriction d'eau en vigueur dans la commune ${insee} (dernier arrêté échu le $(date -d "$expire" +%d/%m/%Y), encore publié par VigiEau) | ${perfdata_vide}"
    exit $OK
fi

# Zone la plus grave : niveau<US>nom<US>fin<US>usages (noms courts)
resultat=$(jq -r '
    def rang: {"vigilance":1,"alerte":2,"alerte_renforcee":3,"crise":4}[.] // 0;
    max_by(.niveauGravite | rang)
    | [.niveauGravite, .nom, (.arrete.dateFinValidite // "" | .[0:10]),
       ([.usages[]? | .nom | sub("\\s*[(:].*$"; "") | if length > 45 then .[0:42] + "…" else . end] | unique | .[0:4] | join(" / ")),
       (.usages | length)]
    | map(tostring) | join("\u001f")
' <<< "$json" 2>/dev/null)
IFS=$'\x1f' read -r niveau zone fin usages nb_usages <<< "$resultat"
r=$(rang "$niveau")
libelle=${niveau//_/ }
fin_txt=""
[[ -n "$fin" ]] && fin_txt=" jusqu'au $(date -d "$fin" +%d/%m/%Y)"
perfdata="'niveau'=${r};$(rang "$niveau_warning");$(rang "$niveau_critical");0;4"

etat=$OK
(( r >= $(rang "$niveau_warning") )) && etat=$WARNING
(( r >= $(rang "$niveau_critical") )) && etat=$CRITICAL
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
echo "${l} - Restriction d'eau niveau ${libelle^^} (${zone})${fin_txt} : ${nb_usages} usage(s) réglementé(s) pour un ${profil} — ${usages} | ${perfdata}"
exit "$etat"
