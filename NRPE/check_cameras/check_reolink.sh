#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_reolink.sh
# Description : Surveille une caméra Reolink par son API : carte SD, signal
#               WiFi, horloge, processeur et micrologiciel
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_reolink.sh <ip> [-p <n>] [-H] [-k] [-w <n>] [-c <n>]
#               [-b <n>] [-d <n>] [-s] [-m] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une carte SD usée se démonte d'elle-même : la caméra continue de montrer son
# image en direct et n'enregistre plus rien. Personne ne le voit avant d'avoir
# besoin d'un enregistrement.
#
# Éprouvée avec un compte administrateur ; un compte « utilisateur » peut se
# voir refuser la lecture de certains réglages. HTTPS s'active dans
# l'application (Réseau > Avancé > Paramètres du port) ; son certificat est
# signé par elle-même, il n'est donc pas vérifié. Les modèles sans serveur HTTP
# (E1, E1 Pro anciennes, caméras sur batterie) se contrôlent avec
# check_camera_onvif.sh ou à travers leur enregistreur.
#
# Contrôles :
#   - API injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - Carte SD absente → WARNING ; démontée ou non formatée → CRITICAL
#   - Carte pleine, seulement si l'écrasement des anciens enregistrements est
#     coupé → CRITICAL
#   - Signal WiFi, si la caméra n'est pas câblée
#   - Écart d'horloge avec le poller, processeur
#   - Micrologiciel plus récent → dit, WARNING avec -m
#
# Fichier d'identifiants (-C, défaut /etc/centreon/reolink_credentials.conf) :
#   REOLINK_UTILISATEUR="supervision"
#   REOLINK_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_reolink.sh 192.0.2.10
#
#   Caméra reliée à un enregistreur, sans carte :
#   ./check_reolink.sh 192.0.2.10 -s
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_reolink.sh $HOSTADDRESS$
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
insecure=1
processeur_warn=85
processeur_crit=95
barres=1
decalage=60
sans_carte=0
exiger_maj=0
fichier_creds="/etc/centreon/reolink_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Reolink (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Vérifier le certificat (défaut : non, il est signé par l'appareil)
  -w  Processeur en %, WARNING (défaut 85)
  -c  Processeur en %, CRITICAL (défaut 95)
  -b  Barres de signal WiFi sur 4, WARNING à ce niveau et en dessous (défaut 1)
  -d  Écart d'horloge en secondes, WARNING (défaut 60)
  -s  Caméra volontairement sans carte SD
  -m  Signaler un micrologiciel plus récent
  -C  Fichier d'identifiants (défaut /etc/centreon/reolink_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:b:d:smC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=0 ;;
        w) processeur_warn="$OPTARG" ;;
        c) processeur_crit="$OPTARG" ;;
        b) barres="$OPTARG" ;;
        d) decalage="$OPTARG" ;;
        s) sans_carte=1 ;;
        m) exiger_maj=1 ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port processeur_warn processeur_crit barres decalage delai; do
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
for variable in REOLINK_UTILISATEUR REOLINK_MOT_DE_PASSE; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Reolink ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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

# Envoie un lot de commandes ($2, en JSON) et range la réponse dans la variable
# nommée $1. L'adresse porte le jeton : elle passe par la configuration curl,
# comme le lot, et jamais par les arguments
jeton=""
demander() {
    local lot=${2//\\/\\\\} recu
    printf 'url = "%s/api.cgi?cmd=%s%s"\ndata = "%s"\n' "$base_url" "$(jq -r '.[0].cmd' <<< "$2")" "${jeton:+&token=${jeton}}" "${lot//\"/\\\"}" > "$config_curl"
    recu=$(curl -s -S -f --max-time "$delai" "${options_curl[@]}" 2>&1) || {
        recu=$(grep -m1 '^curl: (' <<< "$recu" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140)
        echo "CRITICAL - ${prefixe} : API injoignable (${recu})"; exit $CRITICAL
    }
    jq -e 'type == "array" and length > 0' <<< "$recu" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : ce n'est pas l'API Reolink qui répond"; exit $UNKNOWN; }
    printf -v "$1" '%s' "$recu"
}
demander connexion "$(printf '%s\n%s' "$REOLINK_UTILISATEUR" "$REOLINK_MOT_DE_PASSE" | jq -Rsc 'split("\n") | [{cmd: "Login", param: {User: {Version: "0", userName: .[0], password: .[1]}}}]')"
jeton=$(jq -r '.[0].value.Token.name // empty' <<< "$connexion")
[[ -z "$jeton" ]] && { echo "UNKNOWN - ${prefixe} : connexion refusée ($(jq -r '.[0].error | "\(.detail // "sans motif"), code \(.rspCode // "?")"' <<< "$connexion" | tr '|' '/' | cut -c1-100))"; exit $UNKNOWN; }
# Le nombre de sessions est limité : la sonde referme la sienne en toutes circonstances
fermer() {
    printf 'url = "%s/api.cgi?cmd=Logout&token=%s"\ndata = "[{\\"cmd\\":\\"Logout\\",\\"param\\":{}}]"\n' "$base_url" "$jeton" > "$config_curl"
    curl -s --max-time 5 "${options_curl[@]}" -o /dev/null
    rm -f "$config_curl"
}
trap fermer EXIT

demander etats '[{"cmd":"GetDevInfo","action":0,"param":{"channel":0}},{"cmd":"GetHddInfo","action":0,"param":{}},{"cmd":"GetPerformance","action":0,"param":{}},{"cmd":"GetLocalLink","action":0,"param":{}},{"cmd":"GetWifiSignal","action":0,"param":{}},{"cmd":"GetTime","action":0,"param":{}},{"cmd":"GetRecV20","action":0,"param":{"channel":0}},{"cmd":"GetRec","action":0,"param":{"channel":0}}]'
# Une commande que le modèle ne connaît pas rend une erreur sans nom : seules les réponses valables sont gardées
valeurs=$(jq -c 'map(select(.code == 0) | .value) | add // {}' <<< "$etats")
IFS="$SEP" read -r modele version disques ecrasement processeur debit lien signal < <(jq -r '[(.DevInfo.model // ""), (.DevInfo.firmVer // "" | split("_")[0]), (.HddInfo // [] | length), (.Rec.overwrite // 1), (.Performance.cpuUsed // ""), (.Performance.codecRate // ""), (.LocalLink.activeLink // ""), (.wifiSignal // "")] | map(tostring) | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
[[ -z "$modele" ]] && lecture_ratee
if (( disques == 0 )); then
    (( sans_carte == 0 )) && signaler $WARNING "aucune carte SD"
fi
occupation=""
while IFS="$SEP" read -r numero monte formate capacite libre; do
    [[ -z "$numero" ]] && continue
    if [[ "$formate" != "1" ]]; then signaler $CRITICAL "carte SD non formatée ou illisible"; continue; fi
    if [[ "$monte" != "1" ]]; then signaler $CRITICAL "carte SD démontée"; continue; fi
    (( capacite > 0 )) || { signaler $CRITICAL "carte SD de capacité nulle"; continue; }
    occupation=$(pourcent "$((capacite - libre))" "$capacite")
    mesure "carte_${numero}" "$occupation" %
    # Pleine est l'état normal d'une carte dont les anciens enregistrements sont écrasés
    if [[ "$ecrasement" == "0" ]] && (( libre * 100 < capacite * 3 )); then
        signaler $CRITICAL "carte SD pleine à ${occupation} % et écrasement coupé : plus rien ne s'enregistre"
    fi
done < <(jq -r '.HddInfo[]? | [(.number // 0), (.mount // 0), (.format // 0), (.capacity // 0), (.size // 0)] | map(tostring) | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
[[ "$processeur" =~ ^[0-9]+$ ]] && { comparer "$processeur" "$processeur_warn" "$processeur_crit" "processeur à ${processeur} %"; mesure processeur "$processeur" % "$processeur_warn" "$processeur_crit"; }
reception=""
if [[ "$lien" != "LAN" && "$signal" =~ ^-?[0-9]+$ ]]; then
    # Selon le modèle : barres de 0 à 4, ou puissance reçue en dBm
    if (( signal < 0 )); then
        reception="${signal} dBm"; mesure signal "$signal"
        (( signal < -75 )) && signaler $WARNING "signal WiFi faible, ${reception}"
    else
        reception="${signal} barre(s) sur 4"; mesure signal "$signal" "" "$barres"
        [[ -n "$barres" ]] && (( signal <= ${barres%.*} )) && signaler $WARNING "signal WiFi faible, ${reception}"
    fi
fi
# Le champ isDst manque de fiabilité : l'écart retenu est le plus petit, avec ou sans heure d'été
ecart=$(jq -r 'if .Time.year == null then "" else (.Time | [.year, .mon - 1, .day, .hour, .min, .sec, 0, 0] | mktime) + (.Time.timeZone // 0) - now
    | [., (. - 3600)] | map(fabs) | min | floor end' <<< "$valeurs") || lecture_ratee
if [[ -n "$ecart" ]]; then
    comparer "$ecart" "$decalage" "" "horloge décalée de $(duree "$ecart")"
    mesure decalage_horloge "$ecart" s "$decalage"
fi
[[ "$debit" =~ ^[0-9]+$ ]] && mesure debit_video "$((debit * 1000))" ""
# Question posée à part : la caméra interroge le serveur de Reolink pour y répondre
demander verification '[{"cmd":"CheckFirmware","action":0,"param":{}}]'
nouveau=$(jq -r '.[0] | select(.code == 0) | .value.newFirmware // 0 | tostring | select(. != "0" and . != "")' <<< "$verification")
[[ -n "$nouveau" ]] && (( exiger_maj == 1 )) && signaler $WARNING "micrologiciel plus récent disponible"
conclure "${modele} en ${version}$( (( disques == 0 )) && echo ", sans carte SD")${occupation:+, carte SD remplie à ${occupation} %}${reception:+, WiFi à ${reception}}$([[ "$lien" == "LAN" ]] && echo ", câblée")${nouveau:+, micrologiciel plus récent disponible}"
