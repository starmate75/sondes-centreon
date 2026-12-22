#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_harbor_taches.sh
# Description : Contrôle les tâches de fond d'un registre Harbor :
#               ramasse-miettes, réplications et files d'exécution en pause
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_harbor_taches.sh <ip> [-p <n>] [-H] [-k] [-j <n>]
#               [-r <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Supprimer une image ne libère rien : seul le ramasse-miettes rend l'espace.
# S'il n'est pas planifié ou qu'il échoue, le stockage grossit sans fin alors
# que les règles de rétention semblent faire leur travail.
#
# Contrôles :
#   - dernier ramasse-miettes en échec → WARNING
#   - aucun ramasse-miettes réussi depuis -j jours (défaut 8), ou jamais
#     exécuté → WARNING
#   - dernière réplication d'une règle en échec → CRITICAL
#   - file de tâches en pause → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/harbor_credentials.conf) :
# Compte administrateur :
#   HARBOR_USER="..."
#   HARBOR_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_harbor_taches.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_harbor_taches.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=443
https=1
insecure=0
jours=8
heures=24
fichier_creds="/etc/centreon/harbor_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Harbor tâches (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -j  Âge maximal du dernier ramasse-miettes réussi, en jours (défaut 8 ; 0 =
      pas de contrôle)
  -r  Réplications examinées : démarrées depuis moins de r heures (défaut 24)
  -C  Fichier d'identifiants (défaut /etc/centreon/harbor_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkj:r:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        j) jours="$OPTARG" ;;
        r) heures="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours heures delai; do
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
for variable in HARBOR_USER HARBOR_PASS; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Harbor tâches ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
perfdata=""

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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

compte_curl "$HARBOR_USER" "$HARBOR_PASS"

maintenant=$(date +%s)
appel_json "/api/v2.0/system/gc?page_size=50&sort=-creation_time" passages
IFS="$SEP" read -r statut dernier < <(jq -r '([.[] | select(.job_status != "Running" and .job_status != "Pending" and .job_status != "Scheduled")][0].job_status // "") + "\u001f" + ([.[] | select(.job_status == "Success")][0].update_time // "")' <<< "$passages")
[[ "$statut" == "Error" || "$statut" == "Stopped" ]] && signaler $WARNING "dernier ramasse-miettes en échec (${statut})"
texte_gc="aucun ramasse-miettes réussi connu"
if [[ -n "$dernier" ]]; then
    age=$((maintenant - $(date -d "$dernier" +%s)))
    texte_gc="ramasse-miettes réussi il y a $(duree "$age")"
    mesure age_ramasse_miettes "$age" s "$( (( ${jours%.*} > 0 )) && echo $((${jours%.*} * 86400)))"
    (( ${jours%.*} > 0 && age > ${jours%.*} * 86400 )) && signaler $WARNING "$texte_gc"
elif (( ${jours%.*} > 0 )); then
    signaler $WARNING "$texte_gc"
fi

appel_json "/api/v2.0/replication/policies?page_size=100" regles
appel_json "/api/v2.0/replication/executions?page_size=100&sort=-start_time" executions
en_echec=0
while IFS="$SEP" read -r regle echecs total texte; do
    [[ -z "$regle" ]] && continue
    en_echec=$((en_echec + 1))
    signaler $CRITICAL "réplication ${regle} en échec (${echecs} tâche(s) sur ${total})${texte:+ : ${texte}}"
done < <(jq -r --argjson regles "$(jq -c 'map({key: (.id | tostring), value: .name}) | from_entries' <<< "$regles")" --argjson depuis "$((maintenant - ${heures%.*} * 3600))" '
    [.[] | select((.start_time | sub("\\.[0-9]+"; "") | fromdateiso8601) >= $depuis and .status != "InProgress")] | group_by(.policy_id)[]
    | max_by(.start_time) | select(.status == "Failed")
    | [$regles[.policy_id | tostring] // "n° \(.policy_id)", .failed // 0, .total // 0, (.status_text // "" | .[0:100])] | map(tostring) | join("\u001f")' <<< "$executions")

appel_json "/api/v2.0/jobservice/queues" files
while read -r nom; do
    [[ -n "$nom" ]] && signaler $WARNING "file ${nom} en pause"
done < <(jq -r '.[]? | select(.paused == true) | .job_type' <<< "$files")
en_file=$(jq '[.[]?.count // 0] | add // 0' <<< "$files")
mesure replications_en_echec "$en_echec" "" "" 1
mesure taches_en_file "$en_file"
conclure "${texte_gc}, $(jq 'length' <<< "$regles") règle(s) de réplication, ${en_file} tâche(s) en file"
