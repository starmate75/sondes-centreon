#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pushgateway.sh
# Description : Repère dans une Pushgateway les traitements qui ne poussent
#               plus leurs métriques et les envois rejetés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pushgateway.sh <ip> [-p <n>] [-S] [-k] [-w <n>]
#               [-c <n>] [-i <valeur>] [-x <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La Pushgateway n'oublie rien : elle ressert indéfiniment la dernière valeur
# poussée par un traitement, même arrêté depuis des semaines. Prometheus voit
# donc une métrique toujours fraîche. Seul push_time_seconds dit quand le
# traitement a parlé pour la dernière fois.
#
# Contrôles :
#   - dernier envoi d'un groupe ≥ -w / -c secondes (défaut 26 h / 50 h, pour un
#     traitement quotidien)
#   - dernier envoi rejeté (plus récent que le dernier envoi réussi) → WARNING
#   - aucun groupe → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_pushgateway.sh 192.0.2.10
#
#   Traitement horaire :
#   ./check_pushgateway.sh 192.0.2.10 -i '^synchro' -w 5400 -c 10800
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_pushgateway.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=9091
https=0
insecure=0
age_warning=93600
age_critical=180000
inclusion=""
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Pushgateway (premier argument)
  -p  Port (défaut 9091)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Âge du dernier envoi d'un groupe avant WARNING, en secondes (défaut
      93600, soit 26 h)
  -c  Âge du dernier envoi d'un groupe avant CRITICAL, en secondes (défaut
      180000, soit 50 h)
  -i  Expression régulière des jobs à contrôler (tous par défaut)
  -x  Expression régulière des jobs à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:i:x:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
        i) inclusion="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age_warning age_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Pushgateway ${hote}"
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

appel "/metrics" metriques
[[ "$metriques" == *pushgateway_build_info* ]] || { echo "UNKNOWN - ${prefixe} : ce n'est pas une Pushgateway"; exit $UNKNOWN; }
maintenant=$(date +%s)
total=0; pire=0
while IFS="$SEP" read -r job instance reussi echec; do
    [[ -z "$job" ]] && continue
    [[ -n "$inclusion" && ! "$job" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$job" =~ $exclusion ]] && continue
    total=$((total + 1))
    nom="${job}${instance:+/${instance}}"
    if (( echec > reussi )); then
        signaler $WARNING "${nom} : dernier envoi rejeté"
        (( reussi == 0 )) && continue
    fi
    age=$((maintenant - reussi))
    (( age < 0 )) && age=0
    (( age > pire )) && pire=$age
    comparer "$age" "$age_warning" "$age_critical" "${nom} muet depuis $(duree "$age")"
done < <(awk -v sep="$SEP" '
    function valeur_de(cle) {
        if (!match($0, "[{,]" cle "=\"[^\"]*\"")) return ""
        return substr($0, RSTART + length(cle) + 3, RLENGTH - length(cle) - 4)
    }
    /^push_(failure_)?time_seconds\{/ {
        etiq = $0; sub(/^[^{]*/, "", etiq); sub(/\} +[^ ]+.*$/, "}", etiq)
        v = $0; sub(/^.*\} +/, "", v)
        job[etiq] = valeur_de("job"); instance[etiq] = valeur_de("instance")
        if (/^push_time/) reussi[etiq] = v; else echec[etiq] = v
    }
    END { for (e in job) printf "%s%s%s%s%.0f%s%.0f\n", job[e], sep, instance[e], sep, reussi[e], sep, echec[e] }' <<< "$metriques" | sort)
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun groupe de métriques correspondant"; exit $UNKNOWN; }
mesure groupes "$total"
mesure age_maximal "$pire" s "$age_warning" "$age_critical"
conclure "${total} groupe(s) à jour, le plus ancien envoi date de $(duree "$pire")"
