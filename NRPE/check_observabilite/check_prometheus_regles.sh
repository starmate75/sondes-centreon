#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_prometheus_regles.sh
# Description : Contrôle que les règles de Prometheus s'évaluent : règles en
#               erreur, groupes trop lents pour leur intervalle et groupes qui
#               ne tournent plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_prometheus_regles.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-c <n>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une règle d'alerte en erreur ne se déclenche jamais. Un groupe plus lent que
# son intervalle saute des évaluations, et les alertes arrivent en retard ou
# pas du tout. Dans les deux cas, l'absence d'alerte ressemble à une bonne
# nouvelle.
#
# Contrôles :
#   - règle en erreur → CRITICAL si c'est une alerte, WARNING si c'est un
#     enregistrement
#   - évaluation d'un groupe ≥ -w / -c % de son intervalle (défaut 50 / 90)
#   - groupe sans évaluation depuis trois intervalles → CRITICAL
#   - aucune règle chargée → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_prometheus_regles.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_prometheus_regles.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9090
https=0
insecure=0
charge_warning=50
charge_critical=90
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Prometheus règles (premier argument)
  -p  Port (défaut 9090)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Durée d'évaluation d'un groupe avant WARNING, en % de son intervalle
      (défaut 50)
  -c  Durée d'évaluation d'un groupe avant CRITICAL, en % de son intervalle
      (défaut 90)
  -x  Expression régulière des groupes à ignorer, sur leur nom
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) charge_warning="$OPTARG" ;;
        c) charge_critical="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port charge_warning charge_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Prometheus règles ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
etat=$OK
problemes=()
perfdata=""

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
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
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

appel_json "/api/v1/rules" reponse
groupes=0; regles=0; en_erreur=0; pire=0
maintenant=$(date +%s)
while IFS="$SEP" read -r genre groupe nom type intervalle duree_eval derniere erreur; do
    [[ -z "$genre" ]] && continue
    [[ -n "$exclusion" && "$groupe" =~ $exclusion ]] && continue
    if [[ "$genre" == "regle" ]]; then
        regles=$((regles + 1))
        [[ -z "$erreur" ]] && continue
        en_erreur=$((en_erreur + 1))
        niveau=$WARNING
        [[ "$type" == "alerting" ]] && niveau=$CRITICAL
        signaler "$niveau" "règle ${nom} (${groupe}) en erreur : ${erreur}"
        continue
    fi
    groupes=$((groupes + 1))
    taux=$(LC_ALL=C awk -v d="$duree_eval" -v i="$intervalle" 'BEGIN { printf "%.0f", (i > 0) ? d * 100 / i : 0 }')
    (( taux > pire )) && pire=$taux
    comparer "$taux" "$charge_warning" "$charge_critical" "groupe ${groupe} évalué en ${taux} % de son intervalle"
    # « 0001-01-01 » : groupe chargé, première évaluation à venir
    [[ "$derniere" == 0001-* ]] && continue
    age=$((maintenant - $(date -d "$derniere" +%s)))
    (( age > ${intervalle%.*} * 3 + 60 )) && signaler $CRITICAL "groupe ${groupe} pas évalué depuis $(duree "$age")"
done < <(jq -r '.data.groups[]? | . as $g
    | (["groupe", .name, "", "", .interval, .evaluationTime, .lastEvaluation, ""]),
      (.rules[] | ["regle", $g.name, .name, .type, "", "", "", (if .health == "err" then (.lastError // "erreur" | .[0:140] | gsub("\n"; " ")) else "" end)])
    | map(tostring) | join("\u001f")' <<< "$reponse")

(( regles == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune règle chargée"; exit $UNKNOWN; }
mesure regles "$regles"
mesure regles_en_erreur "$en_erreur" "" 1
mesure charge_du_groupe_le_plus_lent "$pire" % "$charge_warning" "$charge_critical"
conclure "${regles} règle(s) dans ${groupes} groupe(s), groupe le plus lent à ${pire} % de son intervalle"
