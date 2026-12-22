#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_spring_actuator.sh
# Description : Supervise une application Spring Boot par Actuator : état
#               global, composants en panne (base, cache, disque, files) et
#               mémoire Java
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_spring_actuator.sh <ip> [-p <n>] [-S] [-k]
#               [-b <valeur>] [-x <valeur>] [-m <n>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Par défaut, /actuator/health ne donne qu'un mot : UP ou DOWN. Avec
# management.endpoint.health.show-components=always (ou un compte autorisé), la
# sonde nomme le composant fautif. La mémoire exige que le point d'accès
# metrics soit exposé.
#
# Contrôles :
#   - injoignable, ou état DOWN ou OUT_OF_SERVICE → CRITICAL, avec les
#     composants en cause
#   - composant exclu par -x en panne → ignoré
#   - mémoire Java ≥ -m % (défaut 90, si metrics est exposé) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/spring_credentials.conf ;
# facultatif) :
# Si Actuator est protégé ; montre aussi le détail des composants :
#   SPRING_USER="..."
#   SPRING_PASS="..."
# Jeton Bearer, à la place du compte :
#   SPRING_JETON="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_spring_actuator.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_spring_actuator.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8080
https=0
insecure=0
chemin="/actuator"
exclusion=""
memoire_warning=90
fichier_creds="/etc/centreon/spring_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur de l'application (premier argument)
  -p  Port (défaut 8080)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -b  Chemin d'Actuator (défaut /actuator)
  -x  Expression régulière des composants à ignorer
  -m  Mémoire Java avant WARNING, en % du maximum (défaut 90)
  -C  Fichier d'identifiants (défaut /etc/centreon/spring_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skb:x:m:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        b) chemin="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        m) memoire_warning="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port memoire_warning delai; do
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
prefixe="Spring Boot ${hote}"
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

if [[ -n "${SPRING_JETON:-}" ]]; then entete_curl "Authorization: Bearer ${SPRING_JETON}"
elif [[ -n "${SPRING_USER:-}" ]]; then compte_curl "$SPRING_USER" "${SPRING_PASS:-}"; fi

chemin="${chemin%/}"
appel_json "${chemin}/health" sante "503"
statut=$(jq -r '.status // empty' <<< "$sante")
[[ -z "$statut" ]] && { echo "UNKNOWN - ${prefixe} : état absent de ${chemin}/health"; exit $UNKNOWN; }
total=0; ignores=0
while IFS="$SEP" read -r nom etat_composant detail; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    [[ "$etat_composant" == "UP" || "$etat_composant" == "UNKNOWN" ]] && continue
    if [[ -n "$exclusion" && "$nom" =~ $exclusion ]]; then ignores=$((ignores + 1)); continue; fi
    signaler $CRITICAL "composant ${nom} ${etat_composant}${detail:+ : ${detail}}"
# Un composant peut en contenir d'autres ; Spring Boot 2.1 les nommait « details »
done < <(jq -r 'def feuilles($p): to_entries[] | ($p + .key) as $n | .value | if type != "object" then empty elif (.components // null) != null then (.components | feuilles($n + "/")) else [$n, (.status // "UP"), (.details.error // .details.message // "" | tostring | .[0:140] | gsub("\n"; " "))] end;
    (.components // .details // {}) | feuilles("") | join("\u001f")' <<< "$sante")
[[ "$statut" != "UP" && ${#problemes[@]} -eq 0 && "$ignores" == "0" ]] && signaler $CRITICAL "état ${statut}, détail masqué par l'application"
# Somme d'une mesure Actuator, dans « somme » ; vide si elle n'est pas exposée
lire_mesure() {
    appel "${chemin}/metrics/$1?tag=area:heap" valeur "401 403 404"
    # shellcheck disable=SC2154
    somme=$(jq -r '.measurements[0].value // empty | floor' <<< "$valeur" 2>/dev/null)
}
texte=""
lire_mesure jvm.memory.used; utilisee=$somme
if [[ -n "$utilisee" ]]; then
    lire_mesure jvm.memory.max; maximum=$somme
    if (( ${maximum:-0} > 0 )); then
        taux=$((utilisee * 100 / maximum))
        comparer "$taux" "$memoire_warning" "" "mémoire Java à ${taux} %"
        mesure memoire "$taux" % "$memoire_warning"
        texte=", mémoire Java à ${taux} %"
    fi
fi
mesure composants "$total"
mesure composants_en_panne "${#problemes[@]}" "" "" 1
if (( total > 0 )); then conclure "état ${statut}, ${total} composant(s) contrôlé(s)${texte}"; fi
conclure "état ${statut}, composants masqués par l'application${texte}"
