#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cours.sh
# Description : Cours en euros d'un crypto-actif, de l'or ou de l'argent, valeur d'une
#               quantité détenue et variation sur 24 h, 7 jours et 30 jours
#               (en % et en €). Sources sans clé :
#                 crypto : CoinGecko (cours et variations) ;
#                 or     : cours spot de l'once (exchangerate.fun, base USD,
#                          converti EUR = taux EUR / taux XAU), variations de
#                          PAX Gold sur CoinGecko — jeton adossé à une once
#                          d'or physique — faute d'historique chez
#                          exchangerate.fun ;
#                 argent : même principe, cours spot de l'once (XAG),
#                          variations de Kinesis Silver (KAG, adossé à une
#                          once d'argent physique).
#               Tout crypto-actif référencé par CoinGecko est accepté, sous
#               son identifiant d'API (cardano pour ADA) : -l <texte> le
#               recherche par nom ou symbole, ou bien la ligne « API ID »
#               de sa page sur https://www.coingecko.com/fr
#               Seuils -w/-c sur l'amplitude de la variation 24 h (en %,
#               hausse comme baisse).
#               -T : taxe sur la revente (%) ; si elle est non nulle, la
#               sortie ne donne que le net estimé à la vente, et les
#               variations en € portent sur ce net. Défaut pour l'or et l'argent :
#               11,5 % (taxe forfaitaire sur les métaux précieux, 11 % +
#               0,5 % de CRDS) ; 0 pour un crypto-actif. Hors marge du
#               négociant, qui rachète en général sous le cours spot.
# Date        : 2026-10-09
# Version     : 1.7
# MODIF       : 2026-12-19 - 1.7 : argent métal (-a argent), recherche d'un identifiant CoinGecko (-l)
# Usage       : ./check_cours.sh -a <id_coingecko|or|argent> -q <quantité> [-T <%>] [-w <%>] [-c <%>] [-t <timeout>]
#               ./check_cours.sh -l <nom ou symbole>
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   1000 ADA :
#   ./check_cours.sh -a cardano -q 1000
#
#   100 g d'or :
#   ./check_cours.sh -a or -q 100
#
#   1 kg d'argent :
#   ./check_cours.sh -a argent -q 1000
#
#   Rechercher un identifiant CoinGecko d'un crypto-actif (ici Solana) :
#   ./check_cours.sh -l sol
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_cours.sh -a "$_SERVICEACTIF$" -q "$_SERVICEQUANTITE$" -T "$_SERVICETAXE$" -w "$_SERVICEWARNING$" -c "$_SERVICECRITICAL$"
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
readonly COINGECKO="https://api.coingecko.com/api/v3/coins/markets"
readonly CHANGE="https://api.exchangerate.fun/latest"
readonly GRAMMES_PAR_ONCE=31.1034768
readonly REP_CACHE="/var/tmp"
readonly AGE_CACHE_MAX=7200
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -a <id_coingecko|or|argent> -q <quantité> [-T <%>] [-w <%>] [-c <%>] [-t <timeout>]"
    echo "        $(basename "$0") -l <nom ou symbole>"
    echo ""
    echo "  -a  Actif : identifiant CoinGecko (cardano, bitcoin…), « or » ou « argent » (obligatoire)"
    echo "  -q  Quantité détenue : unités pour un crypto-actif, grammes pour l'or et l'argent (obligatoire)"
    echo "  -l  Recherche l'identifiant CoinGecko d'un crypto-actif par nom ou symbole"
    echo "      (ou ligne « API ID » de sa page sur https://www.coingecko.com/fr)"
    echo "  -T  Taxe sur la revente en % (défaut: 11.5 pour l'or et l'argent, 0 sinon)"
    echo "  -w  Variation 24 h WARNING en % (défaut: 10 en crypto, 3 pour l'or, 5 pour l'argent)"
    echo "  -c  Variation 24 h CRITICAL en % (défaut: 20 en crypto, 5 pour l'or, 8 pour l'argent)"
    echo "  -t  Timeout des appels HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}


actif=""
quantite=""
taxe=""
seuil_warning=""
seuil_critical=""
timeout=20
recherche=""

while getopts "a:q:l:T:w:c:t:h" opt; do
    case $opt in
        a) actif="${OPTARG,,}" ;;
        q) quantite="${OPTARG/,/.}" ;;
        l) recherche="$OPTARG" ;;
        T) taxe="${OPTARG/,/.}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }

# Recherche d'identifiant : sortie pour un humain, pas pour Centreon
if [[ -n "$recherche" ]]; then
    resultats=$(curl -s --max-time "$timeout" -G "https://api.coingecko.com/api/v3/search" --data-urlencode "query=${recherche}" 2>/dev/null)
    if ! jq -e '.coins | type == "array"' <<< "$resultats" &>/dev/null; then
        erreur=$(jq -r '.status.error_message? // .error? // empty' <<< "$resultats" 2>/dev/null | cut -c1-60)
        echo "CoinGecko indisponible : ${erreur:-pas de réponse}"; exit $UNKNOWN
    fi
    (( $(jq '.coins | length' <<< "$resultats") > 0 )) || { echo "Aucun crypto-actif trouvé pour « ${recherche} »"; exit $UNKNOWN; }
    jq -r '.coins[:20][] | [.id, .symbol, (.market_cap_rank // "-" | tostring), .name] | @tsv' <<< "$resultats" \
        | awk -F'\t' '{ id[NR] = $1; sy[NR] = $2; rg[NR] = $3; nm[NR] = $4; if (length($1) > l) l = length($1) }
            END { f = "%-" l + 2 "s%-12s%-7s%s\n"; printf f, "IDENTIFIANT (-a)", "SYMBOLE", "RANG", "NOM"
                  for (i = 1; i <= NR; i++) printf f, id[i], sy[i], rg[i], nm[i] }'
    exit $OK
fi

[[ "$actif" =~ ^[a-z0-9-]+$ ]] || { echo "UNKNOWN - Actif manquant ou invalide (-a)"; exit $UNKNOWN; }
[[ "$quantite" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "UNKNOWN - Quantité manquante ou invalide (-q)"; exit $UNKNOWN; }
[[ -z "$taxe" || "$taxe" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "UNKNOWN - Taxe invalide (-T, en %)"; exit $UNKNOWN; }
metal=""
if [[ "$actif" == "or" ]]; then
    : "${seuil_warning:=3}"; : "${seuil_critical:=5}"; : "${taxe:=11.5}"
    id_variations="pax-gold"
    metal="XAU"
elif [[ "$actif" == "argent" ]]; then
    : "${seuil_warning:=5}"; : "${seuil_critical:=8}"; : "${taxe:=11.5}"
    id_variations="kinesis-silver"
    metal="XAG"
else
    : "${seuil_warning:=10}"; : "${seuil_critical:=20}"; : "${taxe:=0}"
    id_variations="$actif"
fi

# Le quota gratuit de CoinGecko est compté par IP publique, partagé avec les
# autres machines de la maison : la dernière bonne réponse sert de secours
cache="${REP_CACHE}/coingecko_${id_variations}.json"
note_cache=""
marche=$(curl -s --max-time "$timeout" "${COINGECKO}?vs_currency=eur&ids=${id_variations}&price_change_percentage=24h,7d,30d" 2>/dev/null)
if jq -e 'type == "array" and length > 0' <<< "$marche" &>/dev/null; then
    printf '%s\n' "$marche" > "${cache}.$$" 2>/dev/null && mv -f "${cache}.$$" "$cache" 2>/dev/null
else
    erreur=$(jq -r '.status.error_message? // .error? // empty' <<< "$marche" 2>/dev/null | cut -c1-60)
    if [[ -s "$cache" ]] && (( $(date +%s) - $(stat -c %Y "$cache") < AGE_CACHE_MAX )); then
        marche=$(cat "$cache")
        note_cache=" [CoinGecko indisponible${erreur:+ : ${erreur}}, données de $(date -d "@$(stat -c %Y "$cache")" +%Hh%M)]"
    elif jq -e 'type == "array"' <<< "$marche" &>/dev/null; then
        echo "UNKNOWN - Actif « ${id_variations} » inconnu de CoinGecko"; exit $UNKNOWN
    else
        echo "UNKNOWN - CoinGecko indisponible : ${erreur:-pas de réponse}"; exit $UNKNOWN
    fi
fi
IFS=$'\x1f' read -r prix_cg nom symbole v24 v7 v30 maj <<< "$(jq -r '.[0] | [.current_price, .name, (.symbol | ascii_upcase), (.price_change_percentage_24h_in_currency // ""), (.price_change_percentage_7d_in_currency // ""), (.price_change_percentage_30d_in_currency // ""), .last_updated] | map(tostring) | join("\u001f")' <<< "$marche")"

if [[ -n "$metal" ]]; then
    taux=$(curl -s --max-time "$timeout" "$CHANGE" 2>/dev/null)
    read -r eur once <<< "$(jq -r --arg m "$metal" '"\(.rates.EUR // "") \(.rates[$m] // "")"' <<< "$taux" 2>/dev/null)"
    if [[ -n "$eur" && -n "$once" ]]; then
        prix_once=$(awk -v e="$eur" -v x="$once" 'BEGIN { printf "%.2f", e / x }')
        source_prix="cours spot"
    else
        prix_once=$prix_cg
        source_prix="${nom}, cours spot indisponible"
    fi
    prix_unitaire=$(awk -v p="$prix_once" -v g="$GRAMMES_PAR_ONCE" 'BEGIN { printf "%.4f", p / g }')
    libelle="Or"
    [[ "$metal" == "XAG" ]] && libelle="Argent"
    [[ "$source_prix" != "cours spot" ]] && libelle="${libelle} (${source_prix})"
    unite=" g"
else
    prix_unitaire=$prix_cg
    libelle="${nom}"
    unite=" ${symbole}"
fi

valeur=$(awk -v p="$prix_unitaire" -v q="$quantite" 'BEGIN { printf "%.2f", p * q }')

# Montant affiché : net après taxe si une taxe est fixée, brut sinon ; les
# variations en € portent sur ce même montant
affiche=$valeur
suffixe=""
perf_vente=""
if awk -v t="$taxe" 'BEGIN { exit !(t > 0) }'; then
    affiche=$(awk -v v="$valeur" -v t="$taxe" 'BEGIN { printf "%.2f", v * (1 - t / 100) }')
    suffixe=" nets (après taxe de ${taxe} %, hors marge du négociant)"
    perf_vente=" 'valeur_nette_vente'=${affiche}EUR;;;0"
fi

# Variation en % et en € : montant passé = montant / (1 + v/100)
variation() {
    [[ -z "$1" ]] && { echo "n.d."; return; }
    awk -v v="$1" -v val="$affiche" 'BEGIN { d = val - val / (1 + v / 100); printf "%+.2f %% (%+.0f €)", v, d }'
}
texte_v="24 h : $(variation "$v24") / 7 j : $(variation "$v7") / 30 j : $(variation "$v30")"

etat=$OK
if [[ -n "$v24" ]]; then
    etat=$(awk -v v="$v24" -v w="$seuil_warning" -v c="$seuil_critical" 'BEGIN { a = (v < 0) ? -v : v; print (a >= c) ? 2 : (a >= w) ? 1 : 0 }')
fi
case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac

echo "${l} - ${libelle} : ${quantite}${unite} = ${affiche} €${suffixe} — ${texte_v}${note_cache} | 'valeur'=${valeur}EUR;;;0${perf_vente} 'cours'=${prix_unitaire}EUR;;;0 'variation_24h'=${v24:-0}%;${seuil_warning};${seuil_critical} 'variation_7j'=${v7:-0}% 'variation_30j'=${v30:-0}%"
exit "$etat"
