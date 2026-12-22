#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_hub_quota.sh
# Description : Mesure le nombre de téléchargements encore permis par Docker
#               Hub depuis cette machine, avant le blocage qui fait échouer les
#               déploiements
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_hub_quota.sh [-w <n>] [-c <n>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Docker Hub limite les téléchargements anonymes par adresse IP publique : tous
# les serveurs d'un même site partagent le quota. Un nœud Kubernetes qui
# redémarre suffit à l'épuiser, et les images ne se téléchargent plus (HTTP
# 429).
#
# La mesure ne consomme rien : Docker Hub ne décompte pas les requêtes HEAD.
#
# Fichier d'identifiants facultatif, pour mesurer le quota d'un compte :
# DOCKERHUB_COMPTE="compte" et DOCKERHUB_JETON="jeton".
#
# Contrôles :
#   - téléchargements restants ≤ -w / -c du quota (défaut 20 / 5 %)
#   - quota épuisé (HTTP 429) → CRITICAL
#   - compte sans limite (abonnement) → OK
#   - Docker Hub injoignable → CRITICAL ; identifiants refusés → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Alerter plus tôt :
#   ./check_docker_hub_quota.sh -w 40 -c 15
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_hub_quota]=/usr/lib/nagios/plugins/check_docker_hub_quota.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=20
seuil_critical=5
fichier_creds="/etc/centreon/dockerhub_credentials.conf"
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Téléchargements restants avant WARNING, en % (défaut 20)
  -c  Téléchargements restants avant CRITICAL, en % (défaut 5)
  -C  Fichier d'identifiants, facultatif (défaut
      /etc/centreon/dockerhub_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 15)
AIDE
}

while getopts "w:c:C:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Quota Docker Hub"
etat=$OK
problemes=()
perfdata=""

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Ajoute un compte et son mot de passe à la configuration curl : le secret
# n'apparaît jamais dans la liste des processus
compte_curl() {
    local texte="$1:$2"
    texte=${texte//\\/\\\\}
    printf 'user = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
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

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${prefixe} : ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
fi
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
compte="anonyme"
if [[ -n "${DOCKERHUB_COMPTE:-}" && -n "${DOCKERHUB_JETON:-}" ]]; then
    compte_curl "$DOCKERHUB_COMPTE" "$DOCKERHUB_JETON"; compte=$DOCKERHUB_COMPTE
fi
reponse=$(curl -s -S --max-time "$delai" --config "$config_curl" 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull' 2>&1) \
    || { echo "CRITICAL - ${prefixe} : Docker Hub injoignable (${reponse:0:120})"; exit $CRITICAL; }
jeton=$(jq -r '.token // empty' <<< "$reponse" 2>/dev/null)
[[ -z "$jeton" ]] && { echo "UNKNOWN - ${prefixe} : jeton refusé ($(jq -r '.details // .message // empty' <<< "$reponse" 2>/dev/null | cut -c1-100))"; exit $UNKNOWN; }
: > "$config_curl"
entete_curl "Authorization: Bearer ${jeton}"
entetes=$(curl -s -S --head --max-time "$delai" --config "$config_curl" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest 2>&1) \
    || { echo "CRITICAL - ${prefixe} : registre Docker Hub injoignable (${entetes:0:120})"; exit $CRITICAL; }
entetes=$(tr -d '\r' <<< "$entetes")
code=$(awk '/^HTTP/ { c = $2 } END { print c }' <<< "$entetes")
[[ "$code" == "429" ]] && { signaler $CRITICAL "quota épuisé (${compte}), plus aucun téléchargement possible"; mesure telechargements_restants 0; conclure ""; }
[[ "$code" == "200" ]] || { echo "UNKNOWN - ${prefixe} : HTTP ${code:-?} du registre"; exit $UNKNOWN; }
# Format des en-têtes : « 100;w=21600 », la fenêtre étant en secondes
limite=$(sed -n 's/^ratelimit-limit: *\([0-9]*\).*/\1/Ip' <<< "$entetes")
restant=$(sed -n 's/^ratelimit-remaining: *\([0-9]*\).*/\1/Ip' <<< "$entetes")
duree_fenetre=$(sed -n 's/^ratelimit-limit:.*w=\([0-9]*\).*/\1/Ip' <<< "$entetes")
[[ -z "$limite" || -z "$restant" ]] && conclure "aucune limite pour ce compte (${compte})"
part=$((restant * 100 / limite))
if (( part <= seuil_critical )); then signaler $CRITICAL "${restant} téléchargement(s) restant(s) sur ${limite} (${compte})"
elif (( part <= seuil_warning )); then signaler $WARNING "${restant} téléchargement(s) restant(s) sur ${limite} (${compte})"; fi
perfdata="'telechargements_restants'=${restant};$((limite * seuil_warning / 100)):;$((limite * seuil_critical / 100)):;0;${limite}"
conclure "${restant} téléchargement(s) restant(s) sur ${limite} par $((duree_fenetre / 3600)) h (${compte})"
