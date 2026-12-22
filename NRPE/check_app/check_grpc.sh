#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_grpc.sh
# Description : Vérifie un service gRPC par le protocole de santé standard
#               (grpc.health.v1) : service en marche et temps de réponse
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_grpc.sh <ip> [-p <n>] [-S] [-k] [-s <valeur>] [-w <n>]
#               [-c <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un test de port ou un simple appel HTTP ne prouvent rien sur un service gRPC,
# qui répond 200 même quand l'appel échoue : le vrai code est dans grpc-status,
# à la fin de la réponse. La sonde construit l'appel Health/Check avec curl,
# sans grpcurl.
#
# Contrôles :
#   - injoignable, ou réponse étrangère à gRPC → CRITICAL
#   - service NOT_SERVING → CRITICAL ; service inconnu du serveur → UNKNOWN
#   - protocole de santé absent du serveur → UNKNOWN
#   - temps de réponse ≥ -w / -c ms (défaut 1000 / 5000)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/grpc_credentials.conf ;
# facultatif) :
# Jeton Bearer, si le service l'exige :
#   GRPC_JETON="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_grpc.sh 192.0.2.10
#
#   Service précis, en TLS :
#   ./check_grpc.sh 192.0.2.10 -S -p 443 -s boutique.Panier
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_grpc.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=50051
https=0
insecure=0
nom_service=""
temps_warning=1000
temps_critical=5000
fichier_creds="/etc/centreon/grpc_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur gRPC (premier argument)
  -p  Port (défaut 50051)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -s  Service à contrôler (serveur entier par défaut)
  -w  Temps de réponse avant WARNING, en ms (défaut 1000)
  -c  Temps de réponse avant CRITICAL, en ms (défaut 5000)
  -C  Fichier d'identifiants (défaut /etc/centreon/grpc_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Sks:w:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        s) nom_service="$OPTARG" ;;
        w) temps_warning="$OPTARG" ;;
        c) temps_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port temps_warning temps_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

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
prefixe="gRPC ${hote}"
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

[[ -n "${GRPC_JETON:-}" ]] && entete_curl "Authorization: Bearer ${GRPC_JETON}"

# Message protobuf : champ 1 (nom du service), précédé des 5 octets d'enveloppe gRPC
taille=$(LC_ALL=C; echo ${#nom_service})
(( taille > 120 )) && { echo "UNKNOWN - Nom de service trop long"; exit $UNKNOWN; }
message='\x00\x00\x00\x00\x00'
(( taille > 0 )) && message=$(printf '\\x00\\x00\\x00\\x00\\x%02x\\x0a\\x%02x%s' $((taille + 2)) "$taille" "$nom_service")
# HTTP/2 sans négociation quand la liaison n'est pas chiffrée
[[ "$schema" == "http" ]] && options_curl+=(--http2-prior-knowledge) || options_curl+=(--http2)
entetes=$(mktemp) && corps_recu=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl" "$entetes" "$corps_recu"' EXIT
temps=$(printf '%b' "$message" | curl -s -S --max-time "$delai" "${options_curl[@]}" -X POST -H 'Content-Type: application/grpc' -H 'TE: trailers' \
    --data-binary @- -D "$entetes" -o "$corps_recu" -w '%{time_total}' "${base_url}/grpc.health.v1.Health/Check" 2>&1)
retour=$?
if (( retour != 0 )); then
    echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$temps" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
    exit $CRITICAL
fi
temps=$(LC_ALL=C awk -v t="$temps" 'BEGIN { printf "%.0f", t * 1000 }')
code_grpc=$(tr -d '\r' < "$entetes" | awk -F': *' 'tolower($1) == "grpc-status" { v = $2 } END { print v }')
detail=$(tr -d '\r' < "$entetes" | awk -F': *' 'tolower($1) == "grpc-message" { v = $2 } END { print substr(v, 1, 120) }')
case $code_grpc in
    0) ;;
    5) echo "UNKNOWN - ${prefixe} : service « ${nom_service} » inconnu du serveur"; exit $UNKNOWN ;;
    7|16) echo "UNKNOWN - ${prefixe} : accès refusé (code gRPC ${code_grpc})"; exit $UNKNOWN ;;
    12) echo "UNKNOWN - ${prefixe} : protocole de santé absent du serveur"; exit $UNKNOWN ;;
    "") echo "CRITICAL - ${prefixe} : réponse sans code gRPC ($(head -1 "$entetes" | tr -d '\r'))"; exit $CRITICAL ;;
    *) echo "CRITICAL - ${prefixe} : code gRPC ${code_grpc}${detail:+ (${detail})}"; exit $CRITICAL ;;
esac
# Réponse : enveloppe de 5 octets, puis champ 1 (état) ; 1 = SERVING, 2 = NOT_SERVING
statut=$(od -An -v -tu1 "$corps_recu" | tr -s ' \n' ' ' | awk '{ print ($6 == 8) ? $7 : 0 }')
nom_affiche=${nom_service:+ ${nom_service}}
case $statut in
    1) ;;
    2) signaler $CRITICAL "service${nom_affiche} hors service (NOT_SERVING)" ;;
    *) signaler $WARNING "état du service${nom_affiche} inconnu (${statut:-vide})" ;;
esac
comparer "$temps" "$temps_warning" "$temps_critical" "réponse en ${temps} ms"
mesure temps_reponse "$temps" ms "$temps_warning" "$temps_critical"
conclure "service${nom_affiche} en marche, réponse en ${temps} ms"
