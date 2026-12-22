#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_redpanda.sh
# Description : Supervise une grappe Redpanda par son API d'administration :
#               nœuds perdus, partitions sans meneur ou sous-répliquées, espace
#               disque
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_redpanda.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Redpanda parle le protocole de Kafka mais n'a ni JVM ni les mêmes outils. Son
# API d'administration résume la santé de toute la grappe. Quand le disque se
# remplit, il refuse les producteurs avant la saturation.
#
# Contrôles :
#   - injoignable, ou grappe sans contrôleur → CRITICAL
#   - nœud arrêté, ou partition sans meneur → CRITICAL
#   - partition sous-répliquée → WARNING
#   - espace libre ≤ -w / -c % (défaut 20 / 10)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/redpanda_credentials.conf ;
# facultatif) :
# Si admin_api_require_auth est actif :
#   REDPANDA_USER="..."
#   REDPANDA_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_redpanda.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_redpanda.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9644
https=0
insecure=0
libre_warning=20
libre_critical=10
fichier_creds="/etc/centreon/redpanda_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Redpanda (premier argument)
  -p  Port (défaut 9644)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Espace disque libre avant WARNING, en % (défaut 20)
  -c  Espace disque libre avant CRITICAL, en % (défaut 10)
  -C  Fichier d'identifiants (défaut /etc/centreon/redpanda_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) libre_warning="$OPTARG" ;;
        c) libre_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port libre_warning libre_critical delai; do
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
prefixe="Redpanda ${hote}"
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

# Somme d'une métrique au format Prometheus lue dans « metriques » ; $2 : motif
# que les étiquettes doivent contenir. Rend une chaîne vide si elle est absente
metrique() {
    awk -v nom="$1" -v motif="${2:-}" '
        index($0, nom) == 1 && substr($0, length(nom) + 1, 1) ~ /[{ ]/ && (motif == "" || $0 ~ motif) {
            reste = $0
            sub(/^[^{ ]+(\{.*\})? +/, "", reste)
            split(reste, champ, " ")
            somme += champ[1]; vu = 1
        }
        END { if (vu) printf "%.10g", somme }' <<< "$metriques"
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

[[ -n "${REDPANDA_USER:-}" ]] && compte_curl "$REDPANDA_USER" "${REDPANDA_PASS:-}"

appel_json "/v1/cluster/health_overview" sante
jq -e 'has("is_healthy")' <<< "$sante" >/dev/null || { echo "UNKNOWN - ${prefixe} : état de la grappe absent de la réponse"; exit $UNKNOWN; }
IFS="$SEP" read -r saine controleur noeuds arretes sans_meneur sous_repliquees raisons < <(jq -r '[.is_healthy, .controller_id // -1, (.all_nodes // [] | length), (.nodes_down // [] | map(tostring) | join(", ")),
    .leaderless_count // (.leaderless_partitions // [] | length), .under_replicated_count // (.under_replicated_partitions // [] | length), (.unhealthy_reasons // [] | join(", "))] | map(tostring) | join("\u001f")' <<< "$sante")
(( controleur < 0 )) && signaler $CRITICAL "aucun contrôleur élu"
[[ -n "$arretes" ]] && signaler $CRITICAL "nœud(s) ${arretes} arrêté(s)"
(( sans_meneur > 0 )) && signaler $CRITICAL "${sans_meneur} partition(s) sans meneur"
(( sous_repliquees > 0 )) && signaler $WARNING "${sous_repliquees} partition(s) sous-répliquée(s)"
[[ "$saine" != "true" && ${#problemes[@]} -eq 0 ]] && signaler $WARNING "grappe déclarée en mauvaise santé (${raisons:-sans raison donnée})"
appel "/public_metrics" metriques
libre=$(metrique redpanda_storage_disk_free_bytes)
taille=$(metrique redpanda_storage_disk_total_bytes)
texte=""
if [[ -n "$libre" && -n "$taille" ]]; then
    taux=$(LC_ALL=C awk -v l="$libre" -v t="$taille" 'BEGIN { printf "%.0f", (t > 0) ? l * 100 / t : 0 }')
    if (( taux <= ${libre_critical%.*} )); then signaler $CRITICAL "plus que ${taux} % de disque libre"
    elif (( taux <= ${libre_warning%.*} )); then signaler $WARNING "plus que ${taux} % de disque libre"; fi
    mesure espace_libre "$taux" %
    texte=", ${taux} % de disque libre"
fi
mesure noeuds "$noeuds"
mesure partitions_sans_meneur "$sans_meneur" "" "" 1
mesure partitions_sous_repliquees "$sous_repliquees" "" 1
conclure "${noeuds} nœud(s) en bonne santé, contrôleur ${controleur}${texte}"
