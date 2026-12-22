#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_invites.sh
# Description : Surveille les machines et conteneurs Proxmox VE : arrêtés alors
#               qu'ils démarrent avec le nœud, verrouillés, en pause ou à court
#               de mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_invites.sh <ip> [-p <n>] [-H] [-k]
#               [-m <valeur>] [-l <n>] [-M <n>] [-E <valeur>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une sauvegarde interrompue laisse un verrou « backup » : la machine tourne,
# mais ne peut plus être ni sauvegardée, ni migrée, ni arrêtée depuis Proxmox.
# Une machine en pause après un disque plein est, elle, affichée « running »
# dans bien des listes.
#
# Contrôles :
#   - machine attendue (-m, ou démarrage automatique) et arrêtée → CRITICAL
#   - machine en pause ou suspendue sur erreur d'écriture → CRITICAL
#   - verrou posé sans tâche en cours depuis -l minutes (défaut 720) → WARNING
#   - mémoire d'un conteneur ≥ -M % (défaut 95) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pve_credentials.conf) :
# Jeton d'API avec le rôle PVEAuditor sur /, donné au compte et au jeton :
#   PVE_JETON="sonde@pve!centreon=<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_proxmox_invites.sh 192.0.2.10
#
#   Trois machines essentielles :
#   ./check_proxmox_invites.sh 192.0.2.10 -m 100,101,205
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_proxmox_invites.sh $HOSTADDRESS$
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
machines_voulues=""
verrou=720
memoire=95
exclusion=""
fichier_creds="/etc/centreon/pve_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Machines Proxmox (premier argument)
  -p  Port (défaut 8006)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -m  Identifiants qui doivent tourner, séparés par des virgules (défaut : ceux
      qui démarrent avec le nœud)
  -l  Durée d'un verrou avant WARNING, en minutes, comptée depuis la dernière
      tâche de la machine (défaut 720)
  -M  Mémoire d'un conteneur avant WARNING, en % (défaut 95)
  -E  Expression régulière des machines à ignorer, sur « identifiant/nom »
  -C  Fichier d'identifiants (défaut /etc/centreon/pve_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkm:l:M:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        m) machines_voulues="$OPTARG" ;;
        l) verrou="$OPTARG" ;;
        M) memoire="$OPTARG" ;;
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
for nombre in port verrou memoire delai; do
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
prefixe="Machines Proxmox ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$config_curl" "$dossier"' EXIT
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

# Lit plusieurs routes à la fois, huit au plus. Entrée : « nom route » par ligne ;
# chaque réponse est rangée dans un fichier de ce nom, dans « dossier »
appel_lot() {
    local nom_lot route_lot reste_lot=$((BUDGET - SECONDS))
    (( reste_lot < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    while read -r nom_lot route_lot; do
        [[ -n "$nom_lot" ]] && printf 'url = "%s%s"\noutput = "%s/%s"\n' "$base_url" "$route_lot" "$dossier" "$nom_lot"
    done > "${dossier}/.liste"
    [[ -s "${dossier}/.liste" ]] || return 0
    curl -s --parallel --parallel-max 8 --max-time "$reste_lot" "${options_curl[@]}" --config "${dossier}/.liste" 2>/dev/null
    return 0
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

appel_json '/api2/json/cluster/resources?type=vm' ressources
machines=$(jq -r '.data[] | select(.template != 1) | [.type, .node, (.vmid | tostring), (.name // ""), (.status // ""), (.lock // ""), (if .type == "lxc" and (.maxmem // 0) > 0 then (.mem // 0) * 100 / .maxmem | floor else 0 end | tostring)] | join("\u001f")' <<< "$ressources") || lecture_ratee
[[ -n "$machines" ]] || { echo "UNKNOWN - ${prefixe} : aucune machine visible, rôle PVEAuditor à donner au compte et au jeton"; exit $UNKNOWN; }
appel_lot < <(while IFS="$SEP" read -r genre noeud id _ situation _; do
    if [[ "$situation" == "running" && "$genre" == "qemu" ]]; then echo "e${id} /api2/json/nodes/${noeud}/${genre}/${id}/status/current"
    elif [[ "$situation" != "running" && -z "$machines_voulues" ]]; then echo "c${id} /api2/json/nodes/${noeud}/${genre}/${id}/config"; fi
done <<< "$machines")
total=0; actives=0; presentes=","; maintenant=$(date +%s)
while IFS="$SEP" read -r genre noeud id nom situation verrou_lu part; do
    presentes+="${id},"
    [[ -n "$exclusion" && "${id}/${nom}" =~ $exclusion ]] && continue
    total=$((total + 1)); titre="${id} (${nom})"
    if [[ "$situation" == "running" ]]; then
        actives=$((actives + 1)); fin_etat=$(jq -r '.data.qmpstatus // ""' "${dossier}/e${id}" 2>/dev/null)
        case $fin_etat in
            paused) signaler $CRITICAL "${titre} en pause sur ${noeud}" ;;
            io-error|internal-error|guest-panicked|watchdog) signaler $CRITICAL "${titre} figée (${fin_etat}) sur ${noeud}" ;;
        esac
        [[ "$genre" == "lxc" ]] && comparer "$part" "$memoire" "" "${titre} : mémoire à ${part} %"
    elif [[ "$situation" == "paused" || "$situation" == "suspended" ]]; then actives=$((actives + 1)); signaler $CRITICAL "${titre} en pause sur ${noeud}"
    elif [[ "$situation" == "unknown" ]]; then signaler $UNKNOWN "${titre} : état inconnu, ${noeud} ne répond plus"
    elif [[ -n "$machines_voulues" ]]; then [[ ",${machines_voulues}," == *",${id},"* ]] && signaler $CRITICAL "${titre} arrêtée sur ${noeud}"
    else [[ "$(jq -r '.data.onboot // 0' "${dossier}/c${id}" 2>/dev/null)" == "1" ]] && signaler $CRITICAL "${titre} arrêtée sur ${noeud}, alors qu'elle démarre avec lui"; fi
    if [[ -n "$verrou_lu" ]]; then
        appel_json "/api2/json/nodes/${noeud}/tasks?vmid=${id}&limit=1&source=all" derniere 595
        IFS="$SEP" read -r en_cours depuis < <(jq -r '(.data[0] // {starttime: 0, endtime: 0}) | [(.endtime == null), .starttime] | map(tostring) | join("\u001f")' <<< "$derniere")
        wait $! || lecture_ratee
        [[ "$en_cours" != "true" ]] && (( (maintenant - depuis) / 60 >= ${verrou%.*} )) && signaler $WARNING "${titre} : verrou « ${verrou_lu} » abandonné (qm unlock ${id})"
    fi
done <<< "$machines"
for id in ${machines_voulues//,/ }; do [[ "$presentes" == *",${id},"* ]] || signaler $CRITICAL "machine ${id} introuvable"; done
mesure machines "$total"
mesure machines_actives "$actives"
conclure "${actives} machine(s) en marche sur ${total}, aucune arrêtée à tort"
