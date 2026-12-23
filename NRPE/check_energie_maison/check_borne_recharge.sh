#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_borne_recharge.sh
# Description : Surveille une borne de recharge pilotée par evcc : service
#               démarré, voiture branchée qui ne charge pas, puissance du
#               raccordement
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_borne_recharge.sh <ip> [-p <n>] [-S] [-k] [-m <n>]
#               [-w <n>] [-c <n>] [-b <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La voiture est branchée, la borne dit oui, et rien ne passe : câble mal
# verrouillé, voiture en erreur ou horloge de charge différée. On s'en aperçoit
# d'habitude le matin.
#
# Contrôles :
#   - evcc injoignable → CRITICAL ; erreur fatale au démarrage → CRITICAL
#   - Voiture branchée, charge autorisée et courant nul depuis plus de -m
#     minutes → WARNING
#   - Voiture déjà au niveau demandé, ou borne en mode arrêt → rien
#   - Puissance prise au réseau et batterie de la maison
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_borne_recharge.sh 192.0.2.10
#
#   Abonnement de 9 kVA :
#   ./check_borne_recharge.sh 192.0.2.10 -w 7500 -c 8800
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_borne_recharge.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=7070
https=0
insecure=0
minutes=30
reseau_warn=""
reseau_crit=""
batterie_warn=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Borne de recharge (premier argument)
  -p  Port (défaut 7070)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -m  Durée d'une charge autorisée sans courant en minutes, WARNING (défaut 30)
  -w  Puissance prise au réseau en W, WARNING (défaut : seulement mesurée)
  -c  Puissance prise au réseau en W, CRITICAL (défaut : aucun)
  -b  Batterie de la maison en %, WARNING en dessous (défaut : seulement
      mesurée)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skm:w:c:b:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        m) minutes="$OPTARG" ;;
        w) reseau_warn="$OPTARG" ;;
        c) reseau_crit="$OPTARG" ;;
        b) batterie_warn="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minutes reseau_warn reseau_crit batterie_warn delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Borne de recharge ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
}

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

appel_json /api/state reponse
# Les anciennes versions enveloppent la réponse dans « result »
reponse=$(jq -c '.result // .' <<< "$reponse")
jq -e 'has("loadpoints") or has("fatal")' <<< "$reponse" >/dev/null 2>&1 || lecture_ratee
while IFS= read -r fatale; do
    [[ -n "$fatale" ]] && signaler $CRITICAL "erreur au démarrage : ${fatale:0:120}"
done < <(jq -r '.fatal // empty | (if type == "array" then .[] else . end) | if type == "object" then ((.class // "") + " " + (.device // "") + " " + (.error // "")) else tostring end' <<< "$reponse")
wait $! || lecture_ratee
IFS="$SEP" read -r version nouvelle titre reseau solaire batterie < <(jq -r '[(.version // "?"), (.availableVersion // ""), (.siteTitle // ""), ((.grid.power // .gridPower) as $g | if $g == null then "" else ($g | round) end), (.pvPower // 0 | round), ((.battery.soc? // .batterySoc) as $b | if $b == null then "" else ($b * 10 | round / 10) end)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee

# Heure de début d'une charge autorisée sans courant, gardée d'un passage à l'autre
fichier_etat="/var/tmp/check_borne_recharge_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
declare -A depuis=() garde=()
while IFS="$SEP" read -r nom instant; do [[ -n "$nom" && "$instant" =~ ^[0-9]+$ ]] && depuis[$nom]=$instant; done < <(cat "$fichier_etat" 2>/dev/null)
maintenant=$(date +%s)
bornes=0; en_charge=0; puissance_totale=0; textes=""
while IFS="$SEP" read -r nom branchee charge autorisee mode_vu puissance niveau; do
    [[ -z "$nom" ]] && continue
    bornes=$((bornes + 1)); puissance_totale=$((puissance_totale + puissance))
    if [[ "$charge" == "true" ]]; then
        en_charge=$((en_charge + 1)); textes+=", ${nom} en charge à ${puissance} W${niveau:+ (${niveau} %)}"
    elif [[ "$branchee" == "true" && "$autorisee" == "true" ]]; then
        garde[$nom]=${depuis[$nom]:-$maintenant}
        attente=$((maintenant - garde[$nom]))
        if (( attente >= ${minutes%.*} * 60 )); then signaler $WARNING "${nom} : voiture branchée et charge autorisée, mais aucun courant depuis $(duree "$attente")"
        else textes+=", ${nom} attend la voiture"; fi
    elif [[ "$branchee" == "true" ]]; then textes+=", ${nom} branchée sans charger (mode ${mode_vu})"
    else textes+=", ${nom} libre"; fi
done < <(jq -r '.loadpoints[]? | select((.chargerFeatureHeating // false) | not) | (.effectiveLimitSoc // .limitSoc // 0) as $l | (.vehicleSoc // 0) as $s
    | [(.title // .name // "borne"), (.connected // false), (.charging // false), ((.enabled // false) and (.offeredCurrent // .chargeCurrent // 0) > 0 and ($l == 0 or $s == 0 or $s < $l)), (.mode // "?"), (.chargePower // 0 | round), (if $s > 0 then ($s | round) else "" end)] | map(tostring) | join("\u001f")' <<< "$reponse")
wait $! || lecture_ratee
{ for nom in "${!garde[@]}"; do printf '%s%s%s\n' "$nom" "$SEP" "${garde[$nom]}"; done; } > "$fichier_etat" 2>/dev/null || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
(( bornes == 0 && etat == OK )) && { echo "UNKNOWN - ${prefixe} : aucune borne configurée"; exit $UNKNOWN; }
if [[ -n "$reseau" ]]; then
    comparer "$reseau" "$reseau_warn" "$reseau_crit" "${reseau} W pris au réseau"
    perfdata+="'reseau'=${reseau}W;${reseau_warn};${reseau_crit}; "
fi
[[ -n "$batterie" ]] && { comparer_bas "$batterie" "$batterie_warn" "" "batterie de la maison à ${batterie} %"; mesure batterie "$batterie" %; }
mesure charge "$puissance_totale" W
mesure solaire "$solaire" W
mesure bornes_en_charge "$en_charge"
conclure "evcc ${version}${titre:+ (${titre})}${textes}$([[ -n "$nouvelle" && "$nouvelle" != "$version" ]] && echo ", version ${nouvelle} disponible")"
