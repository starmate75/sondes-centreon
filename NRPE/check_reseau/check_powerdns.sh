#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_powerdns.sh
# Description : Supervise un serveur PowerDNS, faisant autorité ou récursif,
#               par son API : réponses en échec, requêtes jetées, latence et
#               version vulnérable
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_powerdns.sh <ip> [-p <n>] [-S] [-k] [-w <n>] [-c <n>]
#               [-l <n>] [-m <n>] [-f <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# PowerDNS lit ses zones dans une base de données : si elle ralentit, les
# requêtes s'empilent et les réponses deviennent SERVFAIL, alors que le port 53
# répond toujours. Le serveur vérifie aussi, de lui-même, si sa version a une
# faille connue, et ne le dit que dans ses compteurs.
#
# Le même contrôle vaut pour le serveur faisant autorité (port 8081) et le
# récursif (port 8082) : la sonde reconnaît lequel répond.
#
# Contrôles :
#   - part de SERVFAIL ≥ -w / -c % sur -f minutes (défaut 5 / 20), à partir de
#     -m requêtes
#   - latence moyenne ≥ -l ms (défaut 200) → WARNING
#   - version vulnérable (security-status 3) → CRITICAL ; mise à jour
#     conseillée (2) → WARNING
#   - autorité : zone primaire non notifiée à ses secondaires → WARNING ;
#     requêtes trop vieilles jetées → WARNING
#   - récursif : requêtes jetées pour surcharge → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/powerdns_credentials.conf) :
# Valeur de api-key dans la configuration de PowerDNS :
#   POWERDNS_CLE="<clé>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_powerdns.sh 192.0.2.10
#
#   Récursif de PowerDNS :
#   ./check_powerdns.sh 192.0.2.10 -p 8082
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_powerdns.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8081
https=0
insecure=0
seuil_warning=5
seuil_critical=20
latence=200
minimum=50
fenetre=15
fichier_creds="/etc/centreon/powerdns_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur PowerDNS (premier argument)
  -p  Port (défaut 8081)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -w  Réponses SERVFAIL avant WARNING, en % des requêtes (défaut 5)
  -c  Réponses SERVFAIL avant CRITICAL, en % des requêtes (défaut 20)
  -l  Latence moyenne avant WARNING, en ms (défaut 200)
  -m  Nombre de requêtes sur la période en dessous duquel les parts ne sont pas
      jugées (défaut 50)
  -f  Période examinée, en minutes (défaut 15)
  -C  Fichier d'identifiants (défaut /etc/centreon/powerdns_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skw:c:l:m:f:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) latence="$OPTARG" ;;
        m) minimum="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical latence minimum fenetre delai; do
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
[[ -n "${POWERDNS_CLE:-}" ]] || { echo "UNKNOWN - POWERDNS_CLE absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="PowerDNS ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_powerdns_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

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

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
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
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

entete_curl "X-API-Key: ${POWERDNS_CLE}"

appel_json '/api/v1/servers/localhost' serveur
genre=$(jq -r '.daemon_type // empty' <<< "$serveur"); version=$(jq -r '.version // "?"' <<< "$serveur")
[[ -n "$genre" ]] || { echo "UNKNOWN - ${prefixe} : ce n'est pas l'API de PowerDNS"; exit $UNKNOWN; }
appel_json '/api/v1/servers/localhost/statistics' brut
lignes=$(jq -r '.[] | select(.type == "StatisticItem") | "\(.name)=\(.value)"' <<< "$brut")
valeur() { local v; v=$(awk -F= -v c="$1" '$1 == c { print $2; exit }' <<< "$lignes"); echo "${v:-0}"; }
if [[ "$genre" == "recursor" ]]; then
    questions=$(( $(valeur questions) )); echecs=$(valeur servfail-answers); jetees=$(valeur over-capacity-drops); latence_us=$(valeur qa-latency); libelle="récursif"
else
    questions=$(( $(valeur udp-queries) + $(valeur tcp-queries) )); echecs=$(valeur servfail-packets); jetees=$(valeur timedout-packets); latence_us=$(valeur latency); libelle="autorité"
fi
hausse_de questions "$questions"; questions=$hausse
hausse_de echecs "$echecs"; echecs=$hausse
hausse_de jetees "$jetees"; jetees=$hausse
enregistrer
part=$(( questions > 0 ? echecs * 100 / questions : 0 ))
latence_ms=$(LC_ALL=C awk -v u="$latence_us" 'BEGIN { printf "%.1f", u / 1000 }')
(( questions >= ${minimum%.*} )) && comparer "$part" "$seuil_warning" "$seuil_critical" "${part} % de réponses en échec (SERVFAIL) en ${fenetre} min"
(( jetees > 0 )) && signaler $WARNING "${jetees} requête(s) jetée(s) en ${fenetre} min, serveur débordé"
comparer "$latence_ms" "$latence" "" "latence moyenne de ${latence_ms} ms"
case $(valeur security-status) in 3) signaler $CRITICAL "version ${version} vulnérable, mise à jour urgente" ;; 2) signaler $WARNING "version ${version} à mettre à jour" ;; esac
nb_zones=0
if [[ "$genre" != "recursor" ]]; then
    appel_json '/api/v1/servers/localhost/zones' zones
    nb_zones=$(jq 'length' <<< "$zones")
    retard=$(jq -r '[.[] | select((.kind | ascii_downcase) == "master" or (.kind | ascii_downcase) == "primary") | select((.notified_serial // 0) != 0 and .notified_serial < .serial) | .name | rtrimstr(".")] | join(", ")' <<< "$zones")
    [[ -n "$retard" ]] && signaler $WARNING "zone(s) modifiée(s) sans notification aux secondaires : ${retard}"
    mesure zones "$nb_zones"
fi
mesure requetes "$questions"
mesure reponses_en_echec "$part" "%" "$seuil_warning" "$seuil_critical"
mesure requetes_jetees "$jetees"
mesure latence "$latence_ms" "ms" "$latence"
conclure "${libelle} ${version}, ${questions} requête(s) en ${fenetre} min, latence de ${latence_ms} ms$( [[ "$genre" != "recursor" ]] && echo ", ${nb_zones} zone(s)")"
