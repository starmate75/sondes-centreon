#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_graylog.sh
# Description : Supervise un serveur Graylog : nœud, journal des messages en
#               attente, entrées en panne, notifications système et messages
#               refusés à l'indexation
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_graylog.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-f <n>] [-x <valeur>] [-b <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Graylog encaisse les messages dans un journal sur disque avant de les
# indexer. Si OpenSearch ralentit, le journal grossit pendant des heures sans
# que l'interface paraisse en panne ; une fois plein, les plus anciens messages
# sont supprimés. Les messages que l'index refuse (type de champ incompatible)
# disparaissent, eux, sans bruit.
#
# Contrôles :
#   - injoignable, ou nœud pas « alive » pour le répartiteur de charge →
#     CRITICAL
#   - journal rempli à ≥ -w / -c % (défaut 50 / 80)
#   - grappe OpenSearch / Elasticsearch rouge → CRITICAL, jaune → WARNING
#   - entrée en échec → CRITICAL ; notification système en attente → WARNING
#     (urgente → CRITICAL)
#   - messages refusés à l'indexation sur la fenêtre → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/graylog_credentials.conf ;
# facultatif) :
# Jeton d'accès d'un compte Administrator ou Reader système :
#   GRAYLOG_TOKEN="..."
#   GRAYLOG_USER="..."
#   GRAYLOG_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_graylog.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_graylog.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9000
https=0
insecure=0
journal_warning=50
journal_critical=80
fenetre=60
exclusion="^outdated_version$"
chemin="/api"
fichier_creds="/etc/centreon/graylog_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Graylog (premier argument)
  -p  Port (défaut 9000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Remplissage du journal avant WARNING, en % (défaut 50)
  -c  Remplissage du journal avant CRITICAL, en % (défaut 80)
  -f  Fenêtre d'observation des messages refusés, en minutes (défaut 60)
  -x  Expression régulière des notifications à ignorer, sur leur type (défaut
      ^outdated_version\$)
  -b  Chemin de l'API (défaut /api)
  -C  Fichier d'identifiants (défaut /etc/centreon/graylog_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:f:x:b:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) journal_warning="$OPTARG" ;;
        c) journal_critical="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        b) chemin="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port journal_warning journal_critical fenetre delai; do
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
prefixe="Graylog ${hote}"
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

if [[ -n "${GRAYLOG_TOKEN:-}" ]]; then
    # Graylog attend le jeton comme nom d'utilisateur, avec « token » pour mot de passe
    compte_curl "$GRAYLOG_TOKEN" "token"
elif [[ -n "${GRAYLOG_USER:-}" ]]; then
    compte_curl "$GRAYLOG_USER" "${GRAYLOG_PASS:-}"
else
    echo "UNKNOWN - GRAYLOG_TOKEN ou GRAYLOG_USER absent de ${fichier_creds}"
    exit $UNKNOWN
fi

base_url+="${chemin%/}"
appel "/system/lbstatus" repartiteur "503 429"
[[ "${repartiteur^^}" == *ALIVE* ]] || signaler $CRITICAL "nœud retiré du répartiteur de charge (${repartiteur:0:60})"

appel_json "/system/journal" journal
IFS="$SEP" read -r actif attente taille limite < <(jq -r '[.enabled, .uncommitted_journal_entries // 0, .journal_size // 0, .journal_size_limit // 0] | map(tostring) | join("\u001f")' <<< "$journal")
taux=0
if [[ "$actif" == "true" ]] && (( limite > 0 )); then
    taux=$((taille * 100 / limite))
    comparer "$taux" "$journal_warning" "$journal_critical" "journal rempli à ${taux} %, ${attente} message(s) en attente"
fi

appel_json "/system/indexer/cluster/health" index
couleur=$(jq -r '.status // "?" | ascii_downcase' <<< "$index")
case $couleur in
    green) ;;
    yellow) signaler $WARNING "grappe d'index jaune" ;;
    *) signaler $CRITICAL "grappe d'index ${couleur}" ;;
esac

appel_json "/system/inputstates" entrees
nb_entrees=$(jq '.states | length' <<< "$entrees")
while IFS="$SEP" read -r nom texte; do
    [[ -n "$nom" ]] && signaler $CRITICAL "entrée ${nom} en échec : ${texte}"
done < <(jq -r '.states[] | select(.state == "FAILED" or .state == "FAILING")
    | [.message_input.title, (.detailed_message // "sans message" | .[0:100])] | join("\u001f")' <<< "$entrees")

appel_json "/system/notifications" notifications
while IFS="$SEP" read -r type urgence; do
    [[ -z "$type" ]] && continue
    [[ -n "$exclusion" && "$type" =~ $exclusion ]] && continue
    niveau=$WARNING
    [[ "$urgence" == "urgent" ]] && niveau=$CRITICAL
    signaler "$niveau" "notification ${type}"
done < <(jq -r '.notifications[] | [.type, .severity] | join("\u001f")' <<< "$notifications")

appel_json "/system/indexer/failures/count?since=$(date -u -d "-${fenetre%.*} minutes" +%FT%T.000Z)" refus
nb_refus=$(jq -r '.count // 0' <<< "$refus")
(( nb_refus > 0 )) && signaler $WARNING "${nb_refus} message(s) refusé(s) à l'indexation en ${fenetre} min"

appel_json "/system/throughput" debit
mesure journal "$taux" % "$journal_warning" "$journal_critical"
mesure messages_en_attente "$attente"
mesure debit "$(jq -r '.throughput // 0' <<< "$debit")"
mesure messages_refuses "$nb_refus" "" 1
conclure "nœud en service, journal à ${taux} %, grappe d'index ${couleur}, ${nb_entrees} entrée(s) en marche"
