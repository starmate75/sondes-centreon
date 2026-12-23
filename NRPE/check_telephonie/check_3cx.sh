#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_3cx.sh
# Description : Surveille un standard 3CX (version 20) : trunks, services,
#               appels simultanés, disque, sauvegarde et licence
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_3cx.sh <ip> [-p <n>] [-H] [-k] [-w <n>] [-c <n>]
#               [-d <n>] [-D <n>] [-j <n>] [-b <n>] [-E <valeur>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Au maximum d'appels de la licence, l'appel suivant sonne occupé et rien n'est
# noté dans le journal du standard.
#
# 3CX n'accepte qu'un jeton à la fois par client : réserver un client à cette
# sonde (Integrations > API, accès à la Configuration API).
#
# Contrôles :
#   - Trunk non enregistré → CRITICAL
#   - Service arrêté → CRITICAL
#   - Appels simultanés, disque, et enregistrements ou messagerie arrêtés faute
#     de place
#   - Sauvegarde programmée et récente → WARNING sinon
#   - Licence inactive → CRITICAL ; proche de sa fin → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/3cx_credentials.conf) :
#   TROISCX_CLIENT="supervision"
#   TROISCX_CLE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_3cx.sh 192.0.2.10
#
#   Standard sans sauvegarde programmée :
#   ./check_3cx.sh pbx.example.com -b ''
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_3cx.sh $HOSTADDRESS$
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
appels_warn=75
appels_crit=95
disque_warn=80
disque_crit=92
licence_seuil=30
sauvegarde=8
exclusion=""
fichier_creds="/etc/centreon/3cx_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur 3CX (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Appels en % du maximum de la licence, WARNING (défaut 75)
  -c  Appels en % du maximum de la licence, CRITICAL (défaut 95)
  -d  Disque rempli en %, WARNING (défaut 80)
  -D  Disque rempli en %, CRITICAL (défaut 92)
  -j  Jours restants de licence et de maintenance, WARNING (défaut 30)
  -b  Jours depuis la dernière sauvegarde, WARNING (défaut 8)
  -E  Expression régulière des services à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/3cx_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:d:D:j:b:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) appels_warn="$OPTARG" ;;
        c) appels_crit="$OPTARG" ;;
        d) disque_warn="$OPTARG" ;;
        D) disque_crit="$OPTARG" ;;
        j) licence_seuil="$OPTARG" ;;
        b) sauvegarde="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port appels_warn appels_crit disque_warn disque_crit licence_seuil sauvegarde delai; do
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
for variable in TROISCX_CLIENT TROISCX_CLE; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="3CX ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonction jq : âge d'une date ISO 8601, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def instant: (capture("^(?<j>[0-9]{4}-[0-9]{2}-[0-9]{2})([T ](?<h>[0-9]{2}:[0-9]{2})(?<s>:[0-9]{2})?([.][0-9]+)?)? ?(Z|UTC|(?<g>[+-])(?<o>[0-9]{2}):?(?<m>[0-9]{2}))?$") | ((.j + "T" + (.h // "00:00") + (.s // ":00") + "Z") | fromdateiso8601) - (if .g then ((.o | tonumber) * 3600 + (.m | tonumber) * 60) * (if .g == "+" then 1 else -1 end) else 0 end)); def age: (now - instant) | floor;'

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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

# Le secret passe par l'entrée standard, jamais en argument
appel_json /connect/token jeton "400 401" -X POST --data @- < <(jq -rn --arg c "$TROISCX_CLIENT" --arg s "$TROISCX_CLE" '"grant_type=client_credentials&client_id=" + ($c | @uri) + "&client_secret=" + ($s | @uri)')
jeton=$(jq -r '.access_token // empty' <<< "$jeton")
[[ -z "$jeton" ]] && { echo "UNKNOWN - ${prefixe} : client d'API refusé, identifiant ou clé à vérifier"; exit $UNKNOWN; }
entete_curl "Authorization: Bearer ${jeton}"

appel_json /xapi/v1/SystemStatus systeme
appel_json "/xapi/v1/Services" services
IFS="$SEP" read -r nom version trunks enregistres actifs maximum postes connectes disque licence fin maintenance programmee copie voix messagerie systeme_perdu < <(jq -r "$DATES"'
    def jours: if . == null or startswith("0001") then "" else (-(age) / 86400 | floor | tostring) end;
    if has("TrunksTotal") then [(.FQDN // ""), (.Version // ""), (.TrunksTotal // 0), (.TrunksRegistered // 0), (.CallsActive // 0), (.MaxSimCalls // 0), (.ExtensionsTotal // 0), (.ExtensionsRegistered // 0),
        (if (.TotalDiskSpace // 0) > 0 and .FreeDiskSpace != null then ((.TotalDiskSpace - .FreeDiskSpace) * 1000 / .TotalDiskSpace | round / 10) else (.DiskUsage // "") end),
        .LicenseActive, (.ExpirationDate | jours), (.MaintenanceExpiresAt | jours), .BackupScheduled, (.LastBackupDateTime | if . == null or startswith("0001") then "" else (age / 86400 | floor) end),
        ((.RecordingStopped or .RecordingQuotaReached) // false), ((.VoicemailStopped or .VoicemailQuotaReached) // false), (.HasUnregisteredSystemExtensions // false)] | map(tostring) | join("\u001f") else "" end' <<< "$systeme")
wait $! || lecture_ratee
[[ "$trunks" =~ ^[0-9]+$ ]] || lecture_ratee
(( enregistres < trunks )) && signaler $CRITICAL "$((trunks - enregistres)) trunk(s) non enregistré(s) sur ${trunks}"
while IFS="$SEP" read -r service situation; do
    [[ -z "$service" ]] && continue
    [[ -n "$exclusion" && "$service" =~ $exclusion ]] && continue
    case $situation in
        Running) ;;
        Stopped|Paused) signaler $CRITICAL "service ${service} arrêté" ;;
        *) signaler $WARNING "service ${service} en transition (${situation})" ;;
    esac
done < <(jq -r '.value[]? | [(.DisplayName // .Name), (.Status // "" | tostring)] | join("\u001f")' <<< "$services")
wait $! || lecture_ratee
if (( maximum > 0 )); then
    part=$(pourcent "$actifs" "$maximum")
    comparer "$part" "$appels_warn" "$appels_crit" "${actifs} appels sur ${maximum} permis par la licence"
    mesure appels_part "$part" % "$appels_warn" "$appels_crit"
fi
mesure appels "$actifs"
if [[ -n "$disque" ]]; then
    comparer "$disque" "$disque_warn" "$disque_crit" "disque rempli à ${disque} %"
    mesure disque "$disque" % "$disque_warn" "$disque_crit"
fi
[[ "$voix" == "true" ]] && signaler $WARNING "enregistrement des appels arrêté faute de place"
[[ "$messagerie" == "true" ]] && signaler $WARNING "messagerie vocale arrêtée faute de place"
[[ "$systeme_perdu" == "true" ]] && signaler $WARNING "extension interne du standard non enregistrée"
if [[ -n "$sauvegarde" ]]; then
    if [[ "$programmee" == "false" ]]; then signaler $WARNING "aucune sauvegarde programmée"
    elif [[ -z "$copie" ]]; then signaler $WARNING "jamais sauvegardé"
    else comparer "$copie" "$sauvegarde" "" "dernière sauvegarde il y a ${copie} j"; fi
fi
[[ "$licence" == "false" ]] && signaler $CRITICAL "licence inactive"
for echeance_vue in "licence:${fin}" "maintenance:${maintenance}"; do
    reste=${echeance_vue#*:}
    [[ -z "$reste" || -z "$licence" ]] && continue
    gravite=$CRITICAL
    # Sans maintenance, le standard tourne mais ne reçoit plus de mises à jour
    [[ "$echeance_vue" == maintenance:* ]] && gravite=$WARNING
    if (( reste < 0 )); then signaler "$gravite" "${echeance_vue%%:*} expirée depuis $((-reste)) j"
    else comparer_bas "$reste" "$licence_seuil" "" "${echeance_vue%%:*} expirant dans ${reste} j"; fi
done
mesure trunks_enregistres "$enregistres"
mesure postes_connectes "$connectes"
conclure "${nom:-3CX} ${version}, ${enregistres} trunk(s), ${connectes} poste(s) sur ${postes}, ${actifs} appel(s)"
