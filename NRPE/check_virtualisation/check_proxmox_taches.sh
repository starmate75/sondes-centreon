#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_taches.sh
# Description : Relève les tâches Proxmox VE en échec ou interminables :
#               sauvegardes, migrations, démarrages, élagage
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_taches.sh <ip> [-p <n>] [-H] [-k] [-f <n>]
#               [-w <n>] [-c <n>] [-d <n>] [-E <valeur>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le journal des tâches est partagé entre les nœuds, mais l'interface n'en
# montre que les dernières. Une sauvegarde qui échoue pour une seule machine,
# chaque nuit, y passe inaperçue.
#
# Contrôles :
#   - tâches en échec sur -f heures (défaut 24) ≥ -w / -c (défaut 1 / 10),
#     groupées par type et machine
#   - tâche en cours depuis plus de -d heures (défaut 12) → WARNING
#   - terminée avec des avertissements : comptée, non jugée
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pve_credentials.conf) :
# Jeton d'API avec le rôle PVEAuditor sur /, donné au compte et au jeton :
#   PVE_JETON="sonde@pve!centreon=<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_proxmox_taches.sh 192.0.2.10
#
#   Une semaine de recul :
#   ./check_proxmox_taches.sh 192.0.2.10 -f 168 -c 30
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_proxmox_taches.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8006
https=1
insecure=0
fenetre=24
seuil_warning=1
seuil_critical=10
duree_max=12
exclusion="^(vncproxy|vncshell|termproxy|spiceproxy)$"
fichier_creds="/etc/centreon/pve_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Tâches Proxmox (premier argument)
  -p  Port (défaut 8006)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -f  Période examinée, en heures (défaut 24)
  -w  Tâches en échec avant WARNING (défaut 1)
  -c  Tâches en échec avant CRITICAL (défaut 10)
  -d  Durée d'une tâche en cours avant WARNING, en heures (défaut 12)
  -E  Types de tâches à ignorer, expression régulière (défaut : consoles)
  -C  Fichier d'identifiants (défaut /etc/centreon/pve_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkf:w:c:d:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        d) duree_max="$OPTARG" ;;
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
for nombre in port fenetre seuil_warning seuil_critical duree_max delai; do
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
[[ -n "${PVE_JETON:-}" ]] || { echo "UNKNOWN - PVE_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Tâches Proxmox ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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

# Sans droits, Proxmox VE donne la liste des nœuds sans leurs mesures, et des
# réponses vides partout ailleurs : la sonde serait faussement verte
exiger_droits_pve() {
    jq -e '[.data[]? | select(.type == "node")] | length > 0 and any(.[]; has("maxmem"))' <<< "$1" >/dev/null 2>&1 && return
    echo "UNKNOWN - ${prefixe} : droits insuffisants, rôle PVEAuditor à donner sur / au compte et au jeton"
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

entete_curl "Authorization: PVEAPIToken=${PVE_JETON}"

appel_json '/api2/json/cluster/resources?type=node' noeuds
exiger_droits_pve "$noeuds"
debut=$(( $(date +%s) - ${fenetre%.*} * 3600 )); brut="[]"; lus=0
while IFS= read -r noeud; do
    [[ -z "$noeud" ]] && continue
    appel_json "/api2/json/nodes/${noeud}/tasks?since=${debut}&limit=5000&source=all" liste 595
    [[ "$code_http" == "200" ]] || { signaler $UNKNOWN "tâches de ${noeud} illisibles"; continue; }
    lus=$((lus + 1)); brut=$(printf '%s\n%s' "$brut" "$liste" | jq -sc '.[0] + (.[1].data // [])') || lecture_ratee
done < <(jq -r '.data[] | select(.status == "online") | .node' <<< "$noeuds")
wait $! || lecture_ratee
(( lus > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun nœud lisible, rôle PVEAuditor à donner au compte et au jeton"; exit $UNKNOWN; }
IFS="$SEP" read -r total echecs alertes < <(jq -r --arg e "${exclusion:-^$}" '[.[] | select(.type | test($e) | not)] | [length, ([.[] | select(.endtime != null and (.status // "OK") != "OK" and ((.status // "") | startswith("WARNINGS") | not))] | length), ([.[] | select((.status // "") | startswith("WARNINGS"))] | length)] | map(tostring) | join("\u001f")' <<< "$brut")
wait $! || lecture_ratee
if (( echecs > 0 )); then
    details=$(jq -r --arg e "${exclusion:-^$}" '[.[] | select((.type | test($e) | not) and .endtime != null and (.status // "OK") != "OK" and ((.status // "") | startswith("WARNINGS") | not))] | group_by(.type + " " + (.id // ""))
        | sort_by(-length)[:4][] | (max_by(.endtime)) as $d | "\($d.type)\(if ($d.id // "") != "" then " " + $d.id else "" end) ×\(length) (\($d.status | gsub("[\n|]"; " ") | .[0:70]))"' <<< "$brut" | paste -sd';' | sed 's/;/, /g')
    comparer "$echecs" "$seuil_warning" "$seuil_critical" "${echecs} tâche(s) en échec en ${fenetre%.*} h : ${details}"
fi
while IFS="$SEP" read -r genre id noeud depuis; do
    [[ -n "$genre" ]] && signaler $WARNING "${genre}${id:+ ${id}} en cours sur ${noeud} depuis $(duree "$depuis")"
done < <(jq -r --arg e "${exclusion:-^$}" --argjson m "$(( ${duree_max%.*} * 3600 ))" '.[] | select((.type | test($e) | not) and .endtime == null and (now - .starttime) > $m) | [.type, (.id // ""), .node, (now - .starttime | floor | tostring)] | join("\u001f")' <<< "$brut")
wait $! || lecture_ratee
mesure taches "$total"
mesure taches_en_echec "$echecs" "" "$seuil_warning" "$seuil_critical"
mesure taches_avec_avertissements "$alertes"
conclure "${total} tâche(s) en ${fenetre%.*} h sur ${lus} nœud(s), ${echecs} en échec, ${alertes} avec avertissements"
