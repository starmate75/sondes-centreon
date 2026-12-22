#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kea.sh
# Description : Supervise un serveur DHCP Kea par son API : paire en haute
#               disponibilité rompue, demandes refusées faute d'adresse et
#               adresses en conflit
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kea.sh <ip> [-p <n>] [-S] [-k] [-v <n>] [-d <n>]
#               [-f <n>] [-Z] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Deux serveurs Kea se répartissent les demandes. Si leur liaison se rompt,
# l'un passe en « partner-down » et tout continue ; au second incident, plus
# personne n'obtient d'adresse. Une horloge décalée de plus d'une minute suffit
# à les séparer (« terminated »), et il faut alors les redémarrer.
#
# Le remplissage des plages se mesure avec check_dhcp_pool.sh.
#
# Contrôles :
#   - état de haute disponibilité terminated ou unavailable → CRITICAL ;
#     partner-down, waiting, syncing ou communication interrompue → WARNING
#   - demandes refusées faute d'adresse libre sur -f minutes → CRITICAL
#   - adresses en conflit (declined) ≥ -d (défaut 1) → WARNING
#   - haute disponibilité absente : OK, CRITICAL avec -Z
#
# Fichier d'identifiants (-C, défaut /etc/centreon/kea_credentials.conf ;
# facultatif) :
# Compte de l'API, si l'authentification est activée :
#   KEA_USER="sonde"
#   KEA_PASS="<mot de passe>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_kea.sh 192.0.2.10
#
#   Paire DHCPv6, haute disponibilité exigée :
#   ./check_kea.sh 192.0.2.10 -v 6 -Z
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_kea.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8000
https=0
insecure=0
version_ip=4
declinees=1
fenetre=60
exiger_ha=0
fichier_creds="/etc/centreon/kea_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur DHCP Kea (premier argument)
  -p  Port (défaut 8000)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -v  Service interrogé : 4 pour DHCPv4, 6 pour DHCPv6 (défaut 4)
  -d  Adresses déclarées en conflit avant WARNING (défaut 1)
  -f  Période examinée, en minutes (défaut 60)
  -Z  Exiger la haute disponibilité
  -C  Fichier d'identifiants (défaut /etc/centreon/kea_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skv:d:f:ZC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        v) version_ip="$OPTARG" ;;
        d) declinees="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        Z) exiger_ha=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port version_ip declinees fenetre delai; do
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
prefixe="DHCP Kea ${hote}"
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
fichier_etat="/var/tmp/check_kea_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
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

[[ -n "${KEA_USER:-}" ]] && compte_curl "$KEA_USER" "${KEA_PASS:-}"

[[ "$version_ip" == "4" || "$version_ip" == "6" ]] || { echo "UNKNOWN - Version 4 ou 6 attendue (-v)"; exit $UNKNOWN; }
# Envoie une commande à Kea et range « arguments » dans la variable nommée $2
commande_kea() {
    local lu_kea
    appel_json '/' lu_kea "" -H 'Content-Type: application/json' --data "{\"command\": \"$1\", \"service\": [\"dhcp${version_ip}\"]}"
    # L'agent de contrôle rend un tableau, le démon interrogé en direct (Kea 3) aussi, sauf en cas d'erreur
    lu_kea=$(jq -c 'if type == "array" then .[0] else . end' <<< "$lu_kea")
    if [[ "$(jq -r '.result // 1' <<< "$lu_kea")" != "0" ]]; then
        local texte_kea; texte_kea=$(jq -r '.text // "erreur"' <<< "$lu_kea" | cut -c1-140)
        [[ "$texte_kea" == *"unable to forward"* || "$texte_kea" == *"not configured"* || "$texte_kea" == *"onnect"* ]] && { echo "CRITICAL - ${prefixe} : démon kea-dhcp${version_ip} muet (${texte_kea})"; exit $CRITICAL; }
        echo "UNKNOWN - ${prefixe} : $1 refusé (${texte_kea})"; exit $UNKNOWN
    fi
    printf -v "$2" '%s' "$(jq -c '.arguments' <<< "$lu_kea")"
}
commande_kea status-get situation
commande_kea statistic-get-all compteurs
valeur() { jq -r --arg n "$1" '.[$n][0][0] // 0' <<< "$compteurs"; }
paquets=$(valeur "pkt${version_ip}-received"); refus=$(valeur "v${version_ip}-allocation-fail"); conflits=$(valeur declined-addresses)
hausse_de paquets "$paquets"; paquets=$hausse
hausse_de refus "$refus"; refus=$hausse
enregistrer
(( refus > 0 )) && signaler $CRITICAL "${refus} demande(s) refusée(s) faute d'adresse en ${fenetre} min"
comparer "$conflits" "$declinees" "" "${conflits} adresse(s) en conflit avec une machine configurée à la main"
detail_ha=""; nb_ha=0
while IFS="$SEP" read -r mode local_etat autre_etat contact interrompue; do
    [[ -z "$mode" ]] && continue
    nb_ha=$((nb_ha + 1)); detail_ha="haute disponibilité ${mode} : ${local_etat}, partenaire ${autre_etat:-inconnu}"
    case $local_etat in
        load-balancing|hot-standby|passive-backup|backup) ;;
        terminated|unavailable) signaler $CRITICAL "haute disponibilité arrêtée (${local_etat}), redémarrer les deux serveurs après avoir réglé leur horloge" ;;
        *) signaler $WARNING "haute disponibilité en état ${local_etat}, partenaire ${autre_etat:-inconnu}" ;;
    esac
    [[ "$interrompue" == "true" || "$contact" == "false" ]] && [[ "$local_etat" == "load-balancing" || "$local_etat" == "hot-standby" ]] && signaler $WARNING "liaison avec le partenaire interrompue"
done < <(jq -r '.["high-availability"][]? | [(.["ha-mode"] // "?"), (.["ha-servers"].local.state // "inconnu"), (.["ha-servers"].remote["last-state"] // ""), (.["ha-servers"].remote["in-touch"] | tostring), (.["ha-servers"].remote["communication-interrupted"] | tostring)] | join("\u001f")' <<< "$situation")
wait $! || lecture_ratee
(( exiger_ha == 1 && nb_ha == 0 )) && signaler $CRITICAL "haute disponibilité absente"
mesure paquets_recus "$paquets"
mesure demandes_refusees "$refus" "" "" 1
mesure adresses_en_conflit "$conflits" "" "$declinees"
conclure "DHCPv${version_ip}, ${paquets} demande(s) en ${fenetre} min, en marche depuis $(duree "$(jq -r '.uptime // 0' <<< "$situation")")${detail_ha:+, ${detail_ha}}"
