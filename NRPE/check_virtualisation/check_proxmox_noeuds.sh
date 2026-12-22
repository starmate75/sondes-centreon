#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_noeuds.sh
# Description : Surveille les nœuds d'une grappe Proxmox VE : nœud hors ligne,
#               quorum, processeur, mémoire, disque système et versions
#               différentes
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_noeuds.sh <ip> [-p <n>] [-H] [-k] [-w <n>]
#               [-c <n>] [-x <n>] [-d <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un nœud tombé dans une grappe de cinq ne gêne personne, jusqu'au deuxième. Et
# des nœuds restés sur des versions différentes après une mise à jour
# interrompue refusent les migrations à chaud vers les plus anciens.
#
# Contrôles :
#   - quorum perdu ou nœud hors ligne → CRITICAL
#   - mémoire ≥ -w / -c % (défaut 85 / 95), processeur ≥ -x % (défaut 90) →
#     WARNING
#   - disque système ≥ -d % (défaut 85) → WARNING, dix points de plus →
#     CRITICAL
#   - versions de pve-manager différentes entre les nœuds → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pve_credentials.conf) :
# Jeton d'API avec le rôle PVEAuditor sur /, donné au compte et au jeton :
#   PVE_JETON="sonde@pve!centreon=<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_proxmox_noeuds.sh 192.0.2.10
#
#   Nœuds volontairement chargés en mémoire :
#   ./check_proxmox_noeuds.sh 192.0.2.10 -w 92 -c 98
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_proxmox_noeuds.sh $HOSTADDRESS$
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
seuil_warning=85
seuil_critical=95
cpu_warning=90
disque_warning=85
fichier_creds="/etc/centreon/pve_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Proxmox VE (premier argument)
  -p  Port (défaut 8006)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Mémoire occupée d'un nœud avant WARNING, en % (défaut 85)
  -c  Mémoire occupée d'un nœud avant CRITICAL, en % (défaut 95)
  -x  Processeur d'un nœud avant WARNING, en % (défaut 90)
  -d  Disque système avant WARNING, en % ; CRITICAL dix points plus haut
      (défaut 85)
  -C  Fichier d'identifiants (défaut /etc/centreon/pve_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:x:d:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        x) cpu_warning="$OPTARG" ;;
        d) disque_warning="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical cpu_warning disque_warning delai; do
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
prefixe="Proxmox VE ${hote}"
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

appel_json '/api2/json/cluster/status' grappe
appel_json '/api2/json/cluster/resources?type=node' ressources
exiger_droits_pve "$ressources"
quorum=$(jq -r '[.data[] | select(.type == "cluster") | .quorate] | if length == 0 then "seul" elif .[0] == 1 then "oui" else "non" end' <<< "$grappe") || lecture_ratee
[[ "$quorum" == "non" ]] && signaler $CRITICAL "quorum perdu : plus aucune machine ne peut démarrer ni changer de nœud"
total=0; actifs=0; pire=0; declare -A versions=()
while IFS="$SEP" read -r nom situation cpu memoire disque; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    if [[ "$situation" != "online" ]]; then
        # « unknown » : le nœud ne publie plus ses mesures, sans être forcément tombé
        en_ligne=$(jq -r --arg n "$nom" '[.data[] | select(.type == "node" and .name == $n) | .online] | first // 0' <<< "$grappe")
        if [[ "$en_ligne" == "1" ]]; then signaler $WARNING "nœud ${nom} : en ligne, mais sans mesures (service pvestatd arrêté ?)"; else signaler $CRITICAL "nœud ${nom} hors ligne"; continue; fi
    fi
    actifs=$((actifs + 1)); (( memoire > pire )) && pire=$memoire
    comparer "$memoire" "$seuil_warning" "$seuil_critical" "nœud ${nom} : mémoire à ${memoire} %"
    comparer "$cpu" "$cpu_warning" "" "nœud ${nom} : processeur à ${cpu} %"
    comparer "$disque" "$disque_warning" "${disque_warning:+$((${disque_warning%.*} + 10))}" "nœud ${nom} : disque système à ${disque} %"
    appel_json "/api2/json/nodes/${nom}/version" version 595
    version=$(jq -r '.data.version // ""' <<< "$version")
    [[ -n "$version" ]] && versions[$version]+="${versions[$version]:+, }${nom}"
done < <(jq -r '.data[] | [.node, .status, ((.cpu // 0) * 100 | round), (if (.maxmem // 0) > 0 then (.mem // 0) * 100 / .maxmem | round else 0 end), (if (.maxdisk // 0) > 0 then (.disk // 0) * 100 / .maxdisk | round else 0 end)] | map(tostring) | join("\u001f")' <<< "$ressources")
wait $! || lecture_ratee
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun nœud visible, rôle PVEAuditor à donner au compte et au jeton"; exit $UNKNOWN; }
if (( ${#versions[@]} > 1 )); then
    liste=$(for v in "${!versions[@]}"; do echo "${v} sur ${versions[$v]}"; done | sort | paste -sd';' | sed 's/;/, /g')
    signaler $WARNING "versions différentes : ${liste}"
fi
mesure noeuds "$total"
mesure noeuds_en_ligne "$actifs"
mesure memoire_maximale "$pire" "%" "$seuil_warning" "$seuil_critical"
conclure "${actifs} nœud(s) en ligne sur ${total}, version $(printf '%s' "${!versions[*]}")$( [[ "$quorum" == "oui" ]] && echo ", quorum atteint"), mémoire à ${pire} % au plus"
