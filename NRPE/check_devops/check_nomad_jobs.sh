#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nomad_jobs.sh
# Description : Contrôle les travaux d'une grappe HashiCorp Nomad : services
#               sans instance, instances en attente faute de ressources,
#               exécutions en échec
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nomad_jobs.sh <ip> [-p <n>] [-S] [-k] [-x <valeur>]
#               [-N <valeur>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Nomad affiche « running » pour tout travail qu'il essaie de faire tourner, y
# compris un service dont aucune instance n'a réussi à démarrer. Seul le résumé
# des groupes de tâches dit combien tournent vraiment.
#
# Contrôles :
#   - service ou travail système dont un groupe n'a aucune instance en marche →
#     CRITICAL
#   - instances en attente de placement (ressources ou contraintes
#     insatisfaites) → WARNING
#   - exécution d'un travail « batch » ou périodique terminée en échec →
#     WARNING
#   - travaux arrêtés volontairement ignorés ; aucun travail → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/nomad_credentials.conf ;
# facultatif) :
# Jeton ACL avec namespace:list-jobs, si les ACL sont actives :
#   NOMAD_TOKEN="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_nomad_jobs.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_nomad_jobs.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=4646
https=0
insecure=0
exclusion=""
espace="*"
fichier_creds="/etc/centreon/nomad_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Nomad travaux (premier argument)
  -p  Port (défaut 4646)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -x  Expression régulière des travaux à ignorer
  -N  Espace de noms à contrôler (défaut * : tous)
  -C  Fichier d'identifiants (défaut /etc/centreon/nomad_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skx:N:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        x) exclusion="$OPTARG" ;;
        N) espace="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Nomad travaux ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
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

[[ -n "${NOMAD_TOKEN:-}" ]] && entete_curl "X-Nomad-Token: ${NOMAD_TOKEN}"

appel_json "/v1/jobs?namespace=${espace/\*/%2A}" reponse
total=0; sans_instance=0; en_attente=0
while IFS="$SEP" read -r nom type statut groupe marche demarrage attente echecs; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$type" == "service" || "$type" == "system" ]]; then
        if (( marche == 0 && demarrage == 0 )); then
            sans_instance=$((sans_instance + 1))
            signaler $CRITICAL "${nom}/${groupe} : aucune instance en marche$( (( attente > 0 )) && echo ", ${attente} en attente de ressources")"
        elif (( attente > 0 )); then
            en_attente=$((en_attente + attente))
            signaler $WARNING "${nom}/${groupe} : ${attente} instance(s) en attente de ressources, ${marche} en marche"
        fi
    elif (( attente > 0 && marche == 0 )); then
        en_attente=$((en_attente + attente))
        signaler $WARNING "${nom}/${groupe} : exécution en attente de ressources"
    elif [[ "$statut" == "dead" ]] && (( echecs > 0 )); then
        signaler $WARNING "${nom}/${groupe} : ${echecs} exécution(s) en échec"
    fi
done < <(jq -r '.[] | select(.Stop != true and .Periodic != true and .ParameterizedJob != true)
    # Les exécutions d un travail périodique sont ses enfants : « nom/periodic-<epoque> »
    | . as $j | (.JobSummary.Summary // {}) | to_entries[]
    | [$j.ID, $j.Type, $j.Status, .key, .value.Running // 0, .value.Starting // 0, .value.Queued // 0, .value.Failed // 0]
    | map(tostring) | join("\u001f")' <<< "$reponse")
nb_travaux=$(jq 'length' <<< "$reponse")
(( nb_travaux == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun travail visible"; exit $UNKNOWN; }
mesure travaux "$nb_travaux"
mesure groupes_sans_instance "$sans_instance" "" "" 1
mesure instances_en_attente "$en_attente" "" 1
conclure "${nb_travaux} travail(aux), ${total} groupe(s) de tâches en ordre"
