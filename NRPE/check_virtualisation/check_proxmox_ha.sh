#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_ha.sh
# Description : Contrôle la haute disponibilité de Proxmox VE : ressources en
#               erreur, démons de décision muets et machines protégées qui ne
#               tournent pas
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_ha.sh <ip> [-p <n>] [-H] [-k] [-m <n>] [-a <n>]
#               [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une ressource passée en « error » n'est plus jamais redémarrée par la haute
# disponibilité, même si son nœud tombe : il faut la désactiver puis la
# réactiver à la main. Et un nœud dont le démon pve-ha-lrm est figé finira
# redémarré par son chien de garde.
#
# Contrôles :
#   - ressource en erreur, ou en cours d'isolement (fence, recovery) → CRITICAL
#   - ressource qui devrait tourner et ne tourne pas → CRITICAL
#   - démon de grappe (CRM) ou de nœud (LRM) muet depuis -a secondes (défaut
#     180) → CRITICAL
#   - nœud en maintenance → WARNING
#   - moins de -m ressources protégées → CRITICAL ; aucune ressource : OK,
#     signalé
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pve_credentials.conf) :
# Jeton d'API avec le rôle PVEAuditor sur /, donné au compte et au jeton :
#   PVE_JETON="sonde@pve!centreon=<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_proxmox_ha.sh 192.0.2.10
#
#   Grappe où cinq machines doivent être protégées :
#   ./check_proxmox_ha.sh 192.0.2.10 -m 5
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_proxmox_ha.sh $HOSTADDRESS$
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
minimum=""
age=180
fichier_creds="/etc/centreon/pve_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Haute disponibilité Proxmox (premier argument)
  -p  Port (défaut 8006)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -m  Nombre minimal de ressources protégées attendues (facultatif)
  -a  Âge de l'état des démons avant CRITICAL, en secondes (défaut 180)
  -C  Fichier d'identifiants (défaut /etc/centreon/pve_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkm:a:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        m) minimum="$OPTARG" ;;
        a) age="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minimum age delai; do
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
prefixe="Haute disponibilité Proxmox ${hote}"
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

appel_json '/api2/json/cluster/ha/status/current' actuel
total=0; saines=0; maintenant=$(date +%s); maitre=""
while IFS="$SEP" read -r genre identifiant situation demande noeud horodatage texte; do
    case $genre in
        quorum) [[ "$situation" == "OK" ]] || signaler $CRITICAL "quorum perdu" ;;
        master)
            maitre=$noeud
            [[ "$texte" == *"idle"* ]] && continue
            [[ "$texte" == *"old timestamp"* ]] && { signaler $CRITICAL "démon de décision (pve-ha-crm) de ${noeud} muet, son remplaçant n'a pas encore pris la main"; continue; }
            (( maintenant - horodatage > ${age%.*} )) && signaler $CRITICAL "démon de décision (pve-ha-crm) de ${noeud} muet depuis $(duree $((maintenant - horodatage)))" ;;
        lrm)
            [[ "$texte" == *maintenance* ]] && signaler $WARNING "nœud ${noeud} en maintenance"
            [[ "$texte" == *"old timestamp"* ]] && { signaler $CRITICAL "nœud ${noeud} : pve-ha-lrm muet, nœud figé ou hors ligne"; continue; }
            (( maintenant - horodatage > ${age%.*} )) && signaler $CRITICAL "pve-ha-lrm de ${noeud} muet depuis $(duree $((maintenant - horodatage)))" ;;
        service)
            total=$((total + 1))
            case $situation in
                error) signaler $CRITICAL "${identifiant} en erreur sur ${noeud} : plus jamais relancé sans action (ha-manager set ${identifiant} --state disabled, puis started)" ;;
                fence|recovery) signaler $CRITICAL "${identifiant} : ${situation} en cours depuis ${noeud}" ;;
                started) saines=$((saines + 1)) ;;
                stopped|disabled|ignored) if [[ "$demande" == "started" ]]; then signaler $CRITICAL "${identifiant} arrêté sur ${noeud} alors qu'il doit tourner"; else saines=$((saines + 1)); fi ;;
                *) saines=$((saines + 1)) ;;
            esac ;;
    esac
done < <(jq -r '.data[] | [.type, (.sid // .id // ""), (if .type == "quorum" then .status else (.crm_state // .state // "") end), (.request_state // ""), (.node // ""), (.timestamp // 0), (.status // "")] | map(tostring) | join("\u001f")' <<< "$actuel")
wait $! || lecture_ratee
[[ -n "$minimum" ]] && (( total < ${minimum%.*} )) && signaler $CRITICAL "${total} ressource(s) protégée(s) pour ${minimum} attendue(s)"
mesure ressources "$total"
mesure ressources_saines "$saines"
if (( total == 0 )); then conclure "aucune machine protégée"; fi
conclure "${total} ressource(s) protégée(s), décisions prises par ${maitre:-aucun nœud}"
