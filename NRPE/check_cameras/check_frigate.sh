#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_frigate.sh
# Description : Surveille un enregistreur Frigate : images reçues par caméra,
#               vitesse de détection, coupures et place des enregistrements
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_frigate.sh <ip> [-p <n>] [-S] [-k] [-i <n>] [-s <n>]
#               [-d <n>] [-r <n>] [-w <n>] [-c <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une caméra débranchée laisse sa dernière image à l'écran et la détection
# muette. Frigate mesure les images reçues par seconde : zéro ne trompe pas.
#
# Port 5000 : accès interne sans authentification, à ne pas ouvrir au-delà du
# poller.
#
# Contrôles :
#   - Caméra sans aucune image → CRITICAL ; cadence trop basse ou coupures
#     répétées → WARNING
#   - Détection qui saute des images, détecteur trop lent → WARNING
#   - Statistiques figées depuis plus d'une minute → CRITICAL
#   - Disque des enregistrements : Frigate efface de lui-même les plus anciens,
#     un disque plein raccourcit l'historique
#   - Mise à jour disponible → dite dans la sortie
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_frigate.sh 192.0.2.10
#
#   Caméra de jardin coupée l'hiver :
#   ./check_frigate.sh 192.0.2.10 -E '^jardin$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_frigate.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=5000
https=0
insecure=0
part_images=50
sautees=20
detection_warn=100
coupures=5
disque_warn=90
disque_crit=97
exclusion=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Frigate (premier argument)
  -p  Port (défaut 5000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -i  Images reçues en % de la cadence demandée, WARNING en dessous (défaut 50)
  -s  Images sautées par la détection en %, WARNING (défaut 20)
  -d  Durée d'une détection en ms, WARNING (défaut 100)
  -r  Reconnexions d'une caméra dans l'heure, WARNING (défaut 5)
  -w  Disque des enregistrements en %, WARNING (défaut 90)
  -c  Disque des enregistrements en %, CRITICAL (défaut 97)
  -E  Expression régulière des caméras à ignorer
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Ski:s:d:r:w:c:E:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        i) part_images="$OPTARG" ;;
        s) sautees="$OPTARG" ;;
        d) detection_warn="$OPTARG" ;;
        r) coupures="$OPTARG" ;;
        w) disque_warn="$OPTARG" ;;
        c) disque_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port part_images sautees detection_warn coupures disque_warn disque_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Frigate ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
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

appel_json /api/stats statistiques
IFS="$SEP" read -r version derniere marche age total_disque utilise partage < <(jq -r '.service as $s | ($s.storage | (.["/media/frigate/recordings"] // {})) as $d | [($s.version // "" | split("-")[0]), ($s.latest_version // ""), ($s.uptime // 0), ((now - ($s.last_updated // 0)) | floor), ($d.total // 0), ($d.used // 0), ($s.storage["/dev/shm"] | if .min_shm and .total and .min_shm > .total then "\(.total | floor) Mo pour \(.min_shm | floor) nécessaires" else "" end)] | map(tostring) | join("\u001f")' <<< "$statistiques")
wait $! || lecture_ratee
[[ -z "$version" ]] && lecture_ratee
(( age > 60 )) && signaler $CRITICAL "statistiques figées depuis $(duree "$age")"
total=0; muettes=0
while IFS="$SEP" read -r nom recues attendues sautees_vues traitees detection reconnexions; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if LC_ALL=C awk -v r="$recues" 'BEGIN { exit !(r <= 0) }'; then
        # Le flux met jusqu'à une minute à s'établir au démarrage
        if (( marche < 60 )); then signaler $WARNING "caméra ${nom} : flux en cours d'établissement"
        else muettes=$((muettes + 1)); signaler $CRITICAL "caméra ${nom} : aucune image"; fi
    else
        [[ "$attendues" != "0" ]] && comparer_bas "$(pourcent "$recues" "$attendues")" "$part_images" "" "caméra ${nom} : ${recues} images/s sur ${attendues}"
        [[ "$detection" == "true" ]] && comparer "$(LC_ALL=C awk -v s="$sautees_vues" -v t="$traitees" 'BEGIN { printf "%.1f", (s + t > 0) ? 100 * s / (s + t) : 0 }')" "$sautees" "" "caméra ${nom} : ${sautees_vues} images/s sautées par la détection"
    fi
    comparer "$reconnexions" "$coupures" "" "caméra ${nom} : ${reconnexions} coupures dans l'heure"
    mesure "images_${nom}" "$recues"
done < <(jq -r '.cameras | to_entries[] | .value as $c | [.key, ($c.camera_fps // 0), ($c.expected_fps // 0), ($c.skipped_fps // 0), ($c.process_fps // 0), ($c.detection_enabled // false), ($c.reconnects_last_hour // 0)] | map(tostring) | join("\u001f")' <<< "$statistiques")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune caméra configurée"; exit $UNKNOWN; }
while IFS="$SEP" read -r nom vitesse; do
    [[ -z "$nom" ]] && continue
    comparer "$vitesse" "$detection_warn" "" "détecteur ${nom} : ${vitesse} ms par image"
    mesure "detection_${nom}" "$vitesse" ms "$detection_warn"
done < <(jq -r '.detectors // {} | to_entries[] | [.key, (.value.inference_speed // 0)] | map(tostring) | join("\u001f")' <<< "$statistiques")
wait $! || lecture_ratee
if [[ "$total_disque" != "0" ]]; then
    part=$(pourcent "$utilise" "$total_disque")
    comparer "$part" "$disque_warn" "$disque_crit" "disque des enregistrements à ${part} %"
    mesure disque "$part" % "$disque_warn" "$disque_crit"
fi
[[ -n "$partage" ]] && signaler $WARNING "mémoire partagée trop petite : ${partage}"
mesure cameras "$total"
mesure cameras_muettes "$muettes"
nouveaute=""
[[ -n "$derniere" && "$derniere" != "unknown" && "$derniere" != "$version" ]] && nouveaute=", version ${derniere} disponible"
conclure "version ${version}, ${total} caméra(s) en image$([[ -n "${part:-}" ]] && echo ", disque à ${part} %")${nouveaute}"
