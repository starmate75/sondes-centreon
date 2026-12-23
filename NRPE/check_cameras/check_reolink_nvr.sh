#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_reolink_nvr.sh
# Description : Surveille un enregistreur Reolink (NVR, Home Hub) : canaux
#               déconnectés, enregistrement coupé, disques et piles
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_reolink_nvr.sh <ip> [-p <n>] [-H] [-k] [-n <n>]
#               [-b <n>] [-E <valeur>] [-m] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un enregistreur garde en mémoire une caméra disparue et continue avec les
# autres. Son disque, lui, peut être démonté sans que l'image en direct en
# souffre.
#
# Éprouvée avec un compte administrateur ; un compte « utilisateur » peut se
# voir refuser la lecture de certains réglages. HTTPS s'active dans
# l'application (Réseau > Avancé > Paramètres du port) ; son certificat est
# signé par elle-même, il n'est donc pas vérifié.
#
# Contrôles :
#   - API injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - Caméra déconnectée → CRITICAL ; moins de caméras que -n → CRITICAL
#   - Enregistrement coupé sur un canal → WARNING
#   - Disque absent, démonté ou non formaté → CRITICAL
#   - Pile faible d'une caméra qui n'est pas en charge → WARNING
#   - Appareil sans enregistreur (caméra seule) → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/reolink_credentials.conf) :
#   REOLINK_UTILISATEUR="supervision"
#   REOLINK_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_reolink_nvr.sh 192.0.2.10
#
#   Huit caméras attendues, celle du chantier ignorée :
#   ./check_reolink_nvr.sh 192.0.2.10 -n 8 -E '^Chantier$'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_reolink_nvr.sh $HOSTADDRESS$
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
attendues=""
pile=20
exclusion=""
exiger_maj=0
fichier_creds="/etc/centreon/reolink_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Enregistreur Reolink (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Vérifier le certificat (défaut : non, il est signé par l'appareil)
  -n  Caméras connectées attendues, CRITICAL s'il en manque (défaut : aucun
      contrôle)
  -b  Pile d'une caméra sans fil en %, WARNING en dessous (défaut 20)
  -E  Expression régulière des caméras à ignorer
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

while getopts "p:Hkn:b:E:mC:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=0 ;;
        n) attendues="$OPTARG" ;;
        b) pile="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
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
for nombre in port attendues pile delai; do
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
prefixe="Enregistreur Reolink ${hote}"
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

demander etats '[{"cmd":"GetDevInfo","action":0,"param":{}},{"cmd":"GetHddInfo","action":0,"param":{}},{"cmd":"GetChannelstatus","action":0,"param":{}}]'
valeurs=$(jq -c 'map(select(.code == 0) | .value) | add // {}' <<< "$etats")
IFS="$SEP" read -r modele version genre emplacements < <(jq -r '[(.DevInfo.model // ""), (.DevInfo.firmVer // "" | split("_")[0]), (.DevInfo.exactType // .DevInfo.type // ""), (.DevInfo.channelNum // 0)] | map(tostring) | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
[[ -z "$modele" ]] && lecture_ratee
if [[ "$genre" == *IPC* ]]; then
    echo "UNKNOWN - ${prefixe} : ${modele} est une caméra, pas un enregistreur (check_reolink.sh lui convient)"
    exit $UNKNOWN
fi
total=0; connectees=0; canaux=()
declare -A nom_canal
while IFS="$SEP" read -r numero nom en_ligne; do
    [[ -z "$numero" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); nom_canal[$numero]=$nom
    if [[ "$en_ligne" == "1" ]]; then connectees=$((connectees + 1)); canaux+=("$numero")
    else signaler $CRITICAL "${nom} déconnectée"; fi
done < <(jq -r '.status[]? | select(.online == 1 or (.name // "") != "" or (.uid // "") != "") | [.channel, (if (.name // "") == "" then "canal \(.channel + 1)" else .name end), (.online // 0)] | map(tostring | gsub("[\n\t]"; " ")) | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
(( total == 0 )) && signaler $WARNING "aucune caméra enregistrée"
[[ -n "$attendues" ]] && (( connectees < ${attendues%.*} )) && signaler $CRITICAL "${connectees} caméra(s) connectée(s) sur ${attendues} attendues"
disques=0
while IFS="$SEP" read -r numero monte formate capacite libre; do
    [[ -z "$numero" ]] && continue
    disques=$((disques + 1))
    if [[ "$formate" != "1" ]]; then signaler $CRITICAL "disque $((numero + 1)) non formaté ou illisible"
    elif [[ "$monte" != "1" ]]; then signaler $CRITICAL "disque $((numero + 1)) démonté"
    elif (( capacite > 0 )); then mesure "disque_$((numero + 1))" "$(pourcent "$((capacite - libre))" "$capacite")" %; fi
done < <(jq -r '.HddInfo[]? | [(.number // 0), (.mount // 0), (.format // 0), (.capacity // 0), (.size // 0)] | map(tostring) | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
(( disques == 0 )) && signaler $CRITICAL "aucun disque"
if (( ${#canaux[@]} > 0 )); then
    # Les réponses en erreur perdent leur nom : elles se rattachent aux canaux par leur rang
    liste=$(printf '%s\n' "${canaux[@]}" | jq -sc .)
    demander reglages "$(jq -c '[.[] | {cmd: "GetRecV20", action: 0, param: {channel: .}}, {cmd: "GetBatteryInfo", action: 0, param: {channel: .}}]' <<< "$liste")"
    while IFS="$SEP" read -r numero actif niveau charge; do
        [[ -z "$numero" ]] && continue
        nom=${nom_canal[$numero]}
        [[ "$actif" == "0" ]] && signaler $WARNING "${nom} : enregistrement coupé"
        if [[ "$niveau" =~ ^[0-9]+$ ]]; then
            [[ "$charge" == "charging" || "$charge" == "chargeComplete" ]] || comparer_bas "$niveau" "$pile" "" "${nom} : pile à ${niveau} %"
            mesure "pile_${nom}" "$niveau" % "$pile"
        fi
    done < <(jq -r --argjson c "$liste" '. as $r | $c | to_entries[] | $r[.key * 2] as $e | $r[.key * 2 + 1] as $p
        | [.value, (if $e.code == 0 then ($e.value.Rec.enable // "") else "" end), (if $p.code == 0 then ($p.value.Battery.batteryPercent // "") else "" end), ($p.value.Battery.chargeStatus // "")] | map(tostring) | join("\u001f")' <<< "$reglages")
    wait $! || lecture_ratee
fi
demander verification '[{"cmd":"CheckFirmware","action":0,"param":{}}]'
nouveau=$(jq -r '.[0] | select(.code == 0) | .value.newFirmware // 0 | tostring | select(. != "0" and . != "")' <<< "$verification")
[[ -n "$nouveau" ]] && (( exiger_maj == 1 )) && signaler $WARNING "micrologiciel plus récent disponible"
mesure cameras "$total"
mesure cameras_connectees "$connectees"
conclure "${modele} en ${version}, ${connectees} caméra(s) connectée(s) sur ${total}, ${emplacements} canaux, ${disques} disque(s)${nouveau:+, micrologiciel plus récent disponible}"
