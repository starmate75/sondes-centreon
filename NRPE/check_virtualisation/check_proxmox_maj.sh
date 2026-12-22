#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_maj.sh
# Description : Compte les mises à jour en attente sur chaque nœud Proxmox VE,
#               contrôle l'abonnement et les dépôts mal réglés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_maj.sh <ip> [-p <n>] [-H] [-k] [-w <n>]
#               [-c <n>] [-A] [-j <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans abonnement et sans dépôt gratuit activé, un nœud annonce zéro mise à
# jour : il interroge un dépôt qui le refuse. C'est l'état d'une installation
# neuve. La sonde contrôle donc aussi les dépôts.
#
# Contrôles :
#   - aucun dépôt Proxmox VE utilisable → CRITICAL : le nœud ne se met plus à
#     jour
#   - paquets en attente ≥ -w / -c (défaut 30 / aucun)
#   - avec -A, abonnement absent ou inactif → CRITICAL ; expirant sous -j jours
#     (défaut 30) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pve_credentials.conf) :
# Jeton d'API : rôle PVEAuditor sur /, plus Sys.Modify sur /nodes pour lire les
# mises à jour :
#   PVE_JETON="sonde@pve!centreon=<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_proxmox_maj.sh 192.0.2.10
#
#   Production sous contrat :
#   ./check_proxmox_maj.sh 192.0.2.10 -A -w 10
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_proxmox_maj.sh $HOSTADDRESS$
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
seuil_warning=30
seuil_critical=""
abonnement=0
jours=30
fichier_creds="/etc/centreon/pve_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Mises à jour Proxmox (premier argument)
  -p  Port (défaut 8006)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -w  Paquets en attente sur un nœud avant WARNING (défaut 30)
  -c  Paquets en attente sur un nœud avant CRITICAL (défaut : aucun)
  -A  Exiger un abonnement actif sur chaque nœud
  -j  Fin d'abonnement avant WARNING, en jours (défaut 30)
  -C  Fichier d'identifiants (défaut /etc/centreon/pve_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:Aj:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        A) abonnement=1 ;;
        j) jours="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port seuil_warning seuil_critical jours delai; do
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
prefixe="Mises à jour Proxmox ${hote}"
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

appel_json '/api2/json/cluster/resources?type=node' noeuds
exiger_droits_pve "$noeuds"
total=0; pire=0; somme=0
while IFS= read -r noeud; do
    [[ -z "$noeud" ]] && continue
    total=$((total + 1))
    appel_json "/api2/json/nodes/${noeud}/subscription" contrat 595
    IFS="$SEP" read -r etat_contrat fin < <(jq -r '[(.data.status // "inconnu"), (.data.nextduedate // "")] | join("\u001f")' <<< "$contrat")
    wait $! || lecture_ratee
    appel_json "/api2/json/nodes/${noeud}/apt/repositories" depots "403 595"
    if [[ "$code_http" == "200" ]]; then
        IFS="$SEP" read -r payant gratuit < <(jq -r '[.data.files[]?.repositories[]? | select((.Enabled // 0) == 1) | . as $d | ((.URIs // []) | join(" ")) + " " + ((.Components // []) | join(" "))] | [any(.[]; test("pve-enterprise")), any(.[]; test("pve-no-subscription|pve-test"))] | map(tostring) | join("\u001f")' <<< "$depots")
        wait $! || lecture_ratee
        if [[ "$gratuit" != "true" ]]; then
            if [[ "$payant" != "true" ]]; then signaler $CRITICAL "${noeud} : aucun dépôt Proxmox VE actif, plus de mises à jour"
            elif [[ "${etat_contrat,,}" != "active" ]]; then signaler $CRITICAL "${noeud} : seul le dépôt payant est actif, sans abonnement valable (${etat_contrat}) : plus de mises à jour"; fi
        fi
    else signaler $UNKNOWN "${noeud} : dépôts illisibles (HTTP ${code_http})"; fi
    if (( abonnement == 1 )); then
        if [[ "${etat_contrat,,}" != "active" ]]; then signaler $CRITICAL "${noeud} : abonnement ${etat_contrat}"
        elif [[ -n "$fin" ]]; then
            reste=$(( ($(date -d "$fin" +%s) - $(date +%s)) / 86400 )); (( reste < ${jours%.*} )) && signaler $WARNING "${noeud} : abonnement expirant dans ${reste} j"
        fi
    fi
    appel_json "/api2/json/nodes/${noeud}/apt/update" paquets "403 595"
    [[ "$code_http" == "200" ]] || { signaler $UNKNOWN "${noeud} : mises à jour illisibles, droit Sys.Modify sur /nodes/${noeud} (HTTP ${code_http})"; continue; }
    n=$(jq '.data | length' <<< "$paquets") || lecture_ratee
    somme=$((somme + n)); (( n > pire )) && pire=$n
    comparer "$n" "$seuil_warning" "$seuil_critical" "${noeud} : ${n} paquet(s) en attente"
done < <(jq -r '.data[] | select(.status == "online") | .node' <<< "$noeuds")
wait $! || lecture_ratee
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun nœud visible, rôle PVEAuditor à donner au compte et au jeton"; exit $UNKNOWN; }
mesure noeuds "$total"
mesure paquets_en_attente "$somme"
mesure paquets_maximum "$pire" "" "$seuil_warning" "$seuil_critical"
conclure "${total} nœud(s), ${pire} paquet(s) en attente au plus, dépôts en ordre"
