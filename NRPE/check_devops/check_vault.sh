#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vault.sh
# Description : Supervise un serveur HashiCorp Vault ou OpenBao : scellement,
#               initialisation, rôle dans la grappe et décalage d'horloge
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_vault.sh <ip> [-p <n>] [-H] [-k] [-a] [-d <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un Vault redémarré revient scellé : le processus tourne, le port répond, et
# aucun secret n'est lisible tant que les clés n'ont pas été fournies. Les
# applications ne le découvrent qu'au renouvellement de leur bail, parfois des
# heures plus tard. /sys/health répond sans authentification.
#
# Contrôles :
#   - injoignable, scellé ou pas initialisé → CRITICAL
#   - nœud en attente (standby) → OK, ou WARNING avec -a
#   - nœud actif introuvable depuis un nœud en attente → CRITICAL
#   - décalage d'horloge ≥ -d secondes (défaut 30) → WARNING (il fausse la
#     durée des baux)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_vault.sh 192.0.2.10
#
#   Serveur de développement en HTTP :
#   ./check_vault.sh 192.0.2.10 -H
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vault.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8200
https=1
insecure=0
actif=0
decalage=30
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Vault (premier argument)
  -p  Port (défaut 8200)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -a  Exiger que ce nœud soit l'actif (un nœud en attente devient WARNING)
  -d  Décalage d'horloge avec le poller avant WARNING, en secondes (défaut 30)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkad:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        a) actif=1 ;;
        d) decalage="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port decalage delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Vault ${hote}"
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

# Vault code l'état du nœud dans le code HTTP : 429 attente, 472 et 473
# réplication, 501 pas initialisé, 503 scellé
appel_json "/v1/sys/health" sante "429 472 473 501 503"
IFS="$SEP" read -r initialise scelle attente version grappe heure < <(jq -r '[.initialized, .sealed, .standby, .version // "?", .cluster_name // "", .server_time_utc // 0] | map(tostring) | join("\u001f")' <<< "$sante")
[[ "$initialise" == "null" ]] && { echo "UNKNOWN - ${prefixe} : état absent de /v1/sys/health"; exit $UNKNOWN; }
role="actif"
if [[ "$initialise" != "true" ]]; then
    signaler $CRITICAL "coffre pas initialisé"
elif [[ "$scelle" == "true" ]]; then
    signaler $CRITICAL "coffre scellé, aucun secret lisible"
else
    if [[ "$attente" == "true" ]]; then
        role="en attente"
        (( actif == 1 )) && signaler $WARNING "nœud en attente, un autre est actif"
        appel_json "/v1/sys/leader" meneur
        [[ -z "$(jq -r '.leader_address // empty' <<< "$meneur")" ]] && signaler $CRITICAL "aucun nœud actif connu"
    fi
    ecart=$((heure - $(date +%s)))
    comparer "${ecart#-}" "$decalage" "" "horloge décalée de ${ecart#-} s"
    mesure decalage_horloge "${ecart#-}" s "$decalage"
fi
mesure scelle "$([[ "$scelle" == "true" ]] && echo 1 || echo 0)" "" "" 1
conclure "version ${version}, descellé, nœud ${role}${grappe:+ de ${grappe}}"
