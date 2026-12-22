#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nats_jetstream.sh
# Description : Contrôle le stockage JetStream d'un serveur NATS : espace
#               réservé, flux sans meneur, répliques en retard et consommateurs
#               qui n'avancent plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nats_jetstream.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-c <n>] [-r <n>] [-R <n>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# JetStream conserve les messages jusqu'à la limite de son stockage, puis
# refuse les nouveaux. Un consommateur arrêté ne provoque aucune erreur : son
# retard augmente, et le flux avec lui.
#
# Contrôles :
#   - JetStream désactivé → UNKNOWN
#   - stockage ou mémoire ≥ -w / -c % de la limite du serveur (défaut 80 / 90)
#   - flux répliqué sans meneur → CRITICAL ; réplique hors ligne ou en retard →
#     WARNING
#   - retard d'un consommateur ≥ -r / -R messages (défaut 1000 / 10000)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nats_jetstream.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nats_jetstream.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8222
https=0
insecure=0
stockage_warning=80
stockage_critical=90
retard_warning=1000
retard_critical=10000
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur NATS (premier argument)
  -p  Port (défaut 8222)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Occupation du stockage avant WARNING, en % (défaut 80)
  -c  Occupation du stockage avant CRITICAL, en % (défaut 90)
  -r  Messages en retard d'un consommateur avant WARNING (défaut 1000)
  -R  Messages en retard d'un consommateur avant CRITICAL (défaut 10000)
  -x  Expression régulière des consommateurs à ignorer, sous la forme
      flux/consommateur
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:r:R:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) stockage_warning="$OPTARG" ;;
        c) stockage_critical="$OPTARG" ;;
        r) retard_warning="$OPTARG" ;;
        R) retard_critical="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port stockage_warning stockage_critical retard_warning retard_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="NATS JetStream ${hote}"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

appel_json "/jsz?streams=true&consumers=true&limit=1000" reponse
[[ "$(jq -r '.disabled // false' <<< "$reponse")" == "true" ]] && { echo "UNKNOWN - ${prefixe} : JetStream désactivé sur ce serveur"; exit $UNKNOWN; }
IFS="$SEP" read -r flux consommateurs messages stockage limite memoire limite_memoire < <(jq -r '[.streams // 0, .consumers // 0, .messages // 0, .storage // 0, .config.max_storage // 0, .memory // 0, .config.max_memory // 0] | map(tostring) | join("\u001f")' <<< "$reponse")
taux=0; taux_memoire=0
(( limite > 0 )) && taux=$(LC_ALL=C awk -v u="$stockage" -v l="$limite" 'BEGIN { printf "%.0f", u * 100 / l }')
(( limite_memoire > 0 )) && taux_memoire=$(LC_ALL=C awk -v u="$memoire" -v l="$limite_memoire" 'BEGIN { printf "%.0f", u * 100 / l }')
comparer "$taux" "$stockage_warning" "$stockage_critical" "stockage occupé à ${taux} %"
comparer "$taux_memoire" "$stockage_warning" "$stockage_critical" "mémoire occupée à ${taux_memoire} %"
while IFS="$SEP" read -r nom sans_meneur malades; do
    [[ -z "$nom" ]] && continue
    if [[ "$sans_meneur" == "true" ]]; then signaler $CRITICAL "flux ${nom} sans meneur"
    elif [[ -n "$malades" ]]; then signaler $WARNING "flux ${nom} : réplique(s) ${malades} en retard ou hors ligne"; fi
done < <(jq -r '.account_details[]?.stream_detail[]? | select(.cluster != null)
    | [.name, ((.cluster.leader // "") == "" and (.cluster.replicas // [] | length) > 0), ([.cluster.replicas[]? | select(.offline == true or .current == false) | .name] | join(", "))]
    | map(tostring) | join("\u001f")' <<< "$reponse")
pire=0
while IFS="$SEP" read -r nom retard; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    (( retard > pire )) && pire=$retard
    comparer "$retard" "$retard_warning" "$retard_critical" "consommateur ${nom} en retard de ${retard} messages"
done < <(jq -r '.account_details[]?.stream_detail[]? | .name as $f | .consumer_detail[]? | [$f + "/" + .name, ((.num_pending // 0) + (.num_ack_pending // 0))] | map(tostring) | join("\u001f")' <<< "$reponse")
mesure stockage "$taux" % "$stockage_warning" "$stockage_critical"
mesure messages "$messages"
mesure retard_maximal "$pire" "" "$retard_warning" "$retard_critical"
conclure "${flux} flux et ${consommateurs} consommateur(s), $(octets "$stockage") stockés (${taux} %), retard maximal ${pire} message(s)"
