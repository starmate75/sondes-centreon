#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_uptime_kuma.sh
# Description : Remonte l'état des moniteurs d'un serveur Uptime Kuma :
#               moniteurs en panne, en attente, et certificats proches de
#               l'expiration
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_uptime_kuma.sh <ip> [-p <n>] [-S] [-k] [-i <valeur>]
#               [-x <valeur>] [-c <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Uptime Kuma voit souvent les services depuis un autre réseau que Centreon. La
# sonde rapatrie son verdict par /metrics, la seule interface stable qu'il
# offre, sans dupliquer ses contrôles.
#
# Contrôles :
#   - injoignable → CRITICAL
#   - moniteur en panne → CRITICAL ; moniteur en attente (nouvelles tentatives)
#     → WARNING
#   - certificat d'un moniteur expirant dans moins de -c jours (défaut 14) →
#     WARNING
#   - moniteurs en maintenance comptés à part ; moniteurs en pause absents de
#     /metrics ; aucun moniteur → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/uptime_kuma_credentials.conf
# ; facultatif) :
# Clé d'API, Paramètres > Clés d'API :
#   KUMA_API_KEY="..."
# Si aucune clé d'API n'est active :
#   KUMA_USER="..."
#   KUMA_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_uptime_kuma.sh 192.0.2.10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_uptime_kuma.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=3001
https=0
insecure=0
inclusion=""
exclusion=""
jours_certificat=14
fichier_creds="/etc/centreon/uptime_kuma_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Uptime Kuma (premier argument)
  -p  Port (défaut 3001)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -i  Expression régulière des moniteurs à contrôler, sur leur nom (tous par
      défaut)
  -x  Expression régulière des moniteurs à ignorer, sur leur nom
  -c  Jours restants d'un certificat avant WARNING (défaut 14)
  -C  Fichier d'identifiants (défaut
      /etc/centreon/uptime_kuma_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ski:x:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        i) inclusion="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        c) jours_certificat="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port jours_certificat delai; do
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
prefixe="Uptime Kuma ${hote}"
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

# Valeurs d'une métrique par étiquette : « valeur de $2 <US> somme », une par ligne ;
# $3 : motif que les étiquettes doivent contenir
etiquettes() {
    awk -v nom="$1" -v cle="$2" -v motif="${3:-}" -v sep="$SEP" '
        index($0, nom "{") == 1 && (motif == "" || $0 ~ motif) {
            reste = $0
            sub(/^[^{ ]+\{.*\} +/, "", reste)
            split(reste, champ, " ")
            if (!match($0, "[{,]" cle "=\"[^\"]*\"")) next
            etiquette = substr($0, RSTART + length(cle) + 3, RLENGTH - length(cle) - 4)
            somme[etiquette] += champ[1]
        }
        END { for (e in somme) printf "%s%s%.10g\n", e, sep, somme[e] }' <<< "$metriques" | sort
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

if [[ -n "${KUMA_API_KEY:-}" ]]; then
    compte_curl "" "$KUMA_API_KEY"
elif [[ -n "${KUMA_USER:-}" ]]; then
    compte_curl "$KUMA_USER" "${KUMA_PASS:-}"
else
    echo "UNKNOWN - KUMA_API_KEY ou KUMA_USER absent de ${fichier_creds}"
    exit $UNKNOWN
fi

appel "/metrics" metriques
total=0; en_panne=0; maintenance=0
while IFS="$SEP" read -r nom valeur; do
    [[ -z "$nom" ]] && continue
    [[ -n "$inclusion" && ! "$nom" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $valeur in
        0) en_panne=$((en_panne + 1)); signaler $CRITICAL "${nom} en panne" ;;
        2) signaler $WARNING "${nom} en attente de confirmation" ;;
        3) maintenance=$((maintenance + 1)) ;;
    esac
done < <(etiquettes monitor_status monitor_name)
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun moniteur correspondant dans /metrics"; exit $UNKNOWN; }
while IFS="$SEP" read -r nom jours; do
    [[ -z "$nom" ]] && continue
    [[ -n "$inclusion" && ! "$nom" =~ $inclusion ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    (( ${jours%.*} < ${jours_certificat%.*} )) && signaler $WARNING "certificat de ${nom} : ${jours%.*} jour(s) restant(s)"
done < <(etiquettes monitor_cert_days_remaining monitor_name)
mesure moniteurs "$total"
mesure moniteurs_en_panne "$en_panne" "" "" 1
conclure "${total} moniteur(s) en ligne$( (( maintenance > 0 )) && echo ", dont ${maintenance} en maintenance")"
