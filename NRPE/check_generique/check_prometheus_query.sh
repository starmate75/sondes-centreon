#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prometheus_query.sh
# Description : Exécute une requête PromQL sur un serveur Prometheus et applique
#               des seuils au résultat. Ouvre la supervision de tout ce qui
#               expose des métriques par un exporter
# Date        : 2026-12-23
# Version     : 1.1
# Usage       : ./check_prometheus_query.sh -u <url> -q <requete> [-w <warn>] [-c <crit>]
#               [-a <auth>] [-n <nom_metrique>] [-l <libelle>] [-U <unite>]
#               [-x <diviseur>] [-i] [-z] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

url=""
requete=""
seuil_warning=""
seuil_critical=""
authentification=""
nom_metrique="valeur"
libelle=""
unite=""
diviseur=""
inverser=0
vide_est_ok=0
ignorer_certificat=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -u <url> -q <requete_promql> [options]

  -u  URL de base du serveur Prometheus, ex: http://prometheus:9090 (obligatoire)
  -q  Requête PromQL (obligatoire)
  -w  Seuil warning
  -c  Seuil critical
  -a  Authentification : basic:utilisateur:motdepasse | bearer:jeton
  -n  Nom de la métrique perfdata (défaut valeur)
  -l  Libellé affiché dans la sortie
  -U  Unité ajoutée au perfdata (ex: B, s, %)
  -x  Diviseur appliqué à la valeur
  -i  Inverser les seuils (alerte si la valeur est INFÉRIEURE au seuil)
  -z  Considérer un résultat vide comme OK (valeur 0) au lieu d'UNKNOWN
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

while getopts "u:q:w:c:a:n:l:U:x:t:izkh" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        q) requete="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) authentification="$OPTARG" ;;
        n) nom_metrique="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        U) unite="$OPTARG" ;;
        x) diviseur="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        i) inverser=1 ;;
        z) vide_est_ok=1 ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$url"     ]] && { echo "UNKNOWN - URL manquante (-u)";   exit $UNKNOWN; }
[[ -z "$requete" ]] && { echo "UNKNOWN - Requête manquante (-q)"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="$nom_metrique"

arguments=(-s -S --max-time "$delai" --get --data-urlencode "query=${requete}")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

# Options de curl portant un secret : lues par --config, absentes de la liste des processus
options_secretes=""
option_curl() {
    local valeur=${2//\\/\\\\}
    options_secretes+="$1 = \"${valeur//\"/\\\"}\""$'\n'
}

case "$authentification" in
    basic:*)  option_curl user "${authentification#basic:}" ;;
    bearer:*) option_curl header "Authorization: Bearer ${authentification#bearer:}" ;;
    "")       ;;
    *)        echo "UNKNOWN - Format d'authentification invalide (-a)"; exit $UNKNOWN ;;
esac

reponse=$(curl "${arguments[@]}" --config <(printf '%s' "$options_secretes") "${url%/}/api/v1/query" 2>/dev/null)
if [[ $? -ne 0 || -z "$reponse" ]]; then
    echo "CRITICAL - ${libelle} : Prometheus injoignable sur ${url}"
    exit $CRITICAL
fi

statut_api=$(echo "$reponse" | jq -r '.status // "inconnu"' 2>/dev/null)
if [[ "$statut_api" != "success" ]]; then
    erreur=$(echo "$reponse" | jq -r '.error // "réponse illisible"' 2>/dev/null)
    echo "UNKNOWN - ${libelle} : requête refusée (${erreur})"
    exit $UNKNOWN
fi

nombre_resultats=$(echo "$reponse" | jq -r '.data.result | length' 2>/dev/null)
if [[ "$nombre_resultats" == "0" ]]; then
    if [[ $vide_est_ok -eq 1 ]]; then
        valeur=0
    else
        echo "UNKNOWN - ${libelle} : la requête ne retourne aucune série"
        exit $UNKNOWN
    fi
else
    # On exploite la première série : une requête de supervision doit être agrégée
    valeur=$(echo "$reponse" | jq -r '.data.result[0].value[1]' 2>/dev/null)
fi

if ! [[ "$valeur" =~ ^-?[0-9]+([.][0-9]+)?([eE][-+]?[0-9]+)?$ ]]; then
    echo "UNKNOWN - ${libelle} : valeur non numérique '${valeur}'"
    exit $UNKNOWN
fi

# Normalise la notation scientifique que Prometheus renvoie volontiers
valeur=$(awk -v v="$valeur" 'BEGIN{ printf "%.4f", v }')
[[ -n "$diviseur" ]] && valeur=$(awk -v v="$valeur" -v d="$diviseur" 'BEGIN{ if (d==0) exit 1; printf "%.4f", v/d }')

if [[ "$nombre_resultats" != "0" && "$nombre_resultats" != "1" ]]; then
    complement=" (${nombre_resultats} séries, première retenue)"
else
    complement=""
fi

perfdata="'${nom_metrique}'=${valeur}${unite};${seuil_warning};${seuil_critical};0"

# Compare une valeur à un seuil dans le sens demandé
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" -v inv="$inverser" 'BEGIN { exit !(inv ? (v <= s) : (v >= s)) }'
}

if depasse "$valeur" "$seuil_critical"; then
    echo "CRITICAL - ${libelle} : ${valeur}${unite}${complement} | ${perfdata}"
    exit $CRITICAL
elif depasse "$valeur" "$seuil_warning"; then
    echo "WARNING - ${libelle} : ${valeur}${unite}${complement} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${valeur}${unite}${complement} | ${perfdata}"
exit $OK
