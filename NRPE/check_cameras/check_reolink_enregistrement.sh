#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_reolink_enregistrement.sh
# Description : Contrôle qu'une caméra Reolink enregistre vraiment :
#               enregistrement actif, détections choisies et âge du dernier
#               clip
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_reolink_enregistrement.sh <ip> [-p <n>] [-H] [-k]
#               [-w <n>] [-c <n>] [-y <valeur>] [-n <n>] [-C <valeur>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une caméra qui filme n'est pas une caméra qui garde. Un planning vidé par
# erreur ou une carte morte ne changent rien à l'image en direct : seule la
# date du dernier clip le montre.
#
# Éprouvée avec un compte administrateur ; un compte « utilisateur » peut se
# voir refuser la lecture de certains réglages. HTTPS s'active dans
# l'application (Réseau > Avancé > Paramètres du port) ; son certificat est
# signé par elle-même, il n'est donc pas vérifié.
#
# Contrôles :
#   - API injoignable → CRITICAL ; compte refusé → UNKNOWN
#   - Enregistrement coupé, ou planning sans aucune plage → CRITICAL
#   - Dernier clip plus vieux que les seuils ; aucun depuis le début du mois
#     précédent → CRITICAL
#   - Détection exigée par -y mais coupée ou jamais enregistrée → WARNING
#   - Zone de détection de mouvement vide → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/reolink_credentials.conf) :
#   REOLINK_UTILISATEUR="supervision"
#   REOLINK_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_reolink_enregistrement.sh 192.0.2.10
#
#   Entrée peu passante, personnes et véhicules exigés :
#   ./check_reolink_enregistrement.sh 192.0.2.10 -w 96 -y personne,vehicule
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_reolink_enregistrement.sh $HOSTADDRESS$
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
age_warn=48
age_crit=168
types=""
canal=0
fichier_creds="/etc/centreon/reolink_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Enregistrement Reolink (premier argument)
  -p  Port (défaut 443)
  -H  HTTP simple au lieu de HTTPS
  -k  Vérifier le certificat (défaut : non, il est signé par l'appareil)
  -w  Heures depuis le dernier clip, WARNING (défaut 48)
  -c  Heures depuis le dernier clip, CRITICAL (défaut 168)
  -y  Détections exigées, séparées par des virgules : personne, vehicule,
      animal, visage, colis
  -n  Canal, pour une caméra lue à travers un enregistreur (défaut 0)
  -C  Fichier d'identifiants (défaut /etc/centreon/reolink_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkw:c:y:n:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=0 ;;
        w) age_warn="$OPTARG" ;;
        c) age_crit="$OPTARG" ;;
        y) types="$OPTARG" ;;
        n) canal="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age_warn age_crit canal delai; do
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
prefixe="Enregistrement Reolink ${hote}"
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

canal=${canal%.*}
demander etats "$(jq -nc --argjson c "$canal" '["GetTime", "GetRecV20", "GetRec", "GetAiCfg", "GetMdAlarm"] | map({cmd: ., action: 0, param: {channel: $c}})')"
valeurs=$(jq -c 'map(select(.code == 0) | .value) | add // {}' <<< "$etats")
# Planning : une table par type de détection, ou une seule table sur les anciens modèles
IFS="$SEP" read -r actif plages continu detections zone annee < <(jq -r '
    def fr: {MD: "mouvement", TIMING: "continu", AI_PEOPLE: "personne", AI_VEHICLE: "vehicule", AI_DOG_CAT: "animal", AI_FACE: "visage", AI_PACKAGE: "colis",
             people: "personne", vehicle: "vehicule", dog_cat: "animal", face: "visage", package: "colis"}[.] // ascii_downcase;
    (.Rec.schedule.table) as $t
    | (if ($t | type) == "object" then [$t | to_entries[] | select(.value | tostring | contains("1")) | .key | fr] elif ($t // "" | tostring | test("[1-9]")) then ["planning"] else [] end) as $p
    | [(if .Rec == null then "" else (.Rec.enable // .Rec.schedule.enable // 1) end), ($p | join(",")), ($p | (index("continu") // index("planning")) != null),
       ([.AiDetectType // {} | to_entries[] | select(.value == 1) | .key | fr] | join(",")),
       (.MdAlarm.scope.table // "" | if . == "" then "" else (tostring | contains("1")) end), (.Time.year // "")] | map(tostring) | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
[[ -z "$annee" ]] && lecture_ratee
if [[ -z "$actif" ]]; then signaler $UNKNOWN "réglage de l'enregistrement illisible par ce compte ou ce modèle"
elif [[ "$actif" == "0" ]]; then signaler $CRITICAL "enregistrement coupé"
elif [[ -z "$plages" ]]; then signaler $CRITICAL "planning d'enregistrement sans aucune plage"; fi
[[ "$zone" == "false" ]] && signaler $WARNING "zone de détection de mouvement vide"
IFS=',' read -r -a exigees <<< "${types// /}"
for type in "${exigees[@]}"; do
    [[ -z "$type" ]] && continue
    case $type in personne|vehicule|animal|visage|colis) ;; *) echo "UNKNOWN - Détection inconnue : ${type} (personne, vehicule, animal, visage ou colis)"; exit $UNKNOWN ;; esac
    if [[ ",${detections}," != *",${type},"* ]]; then signaler $WARNING "détection « ${type} » coupée"
    elif [[ "$continu" == "false" && ",${plages}," != *",${type},"* ]]; then signaler $WARNING "détection « ${type} » active mais jamais enregistrée"; fi
done
# Bornes données dans l'heure de la caméra. $1 : 1 pour les jours enregistrés, 0 pour les clips ; $2, $3 : début et fin en JSON
chercher() {
    demander trouvailles "$(jq -nc --argjson c "$canal" --argjson s "$1" --argjson d "$2" --argjson f "$3" '
        def borne: {year: .[0], mon: .[1], day: .[2], hour: .[3], min: .[4], sec: .[5]};
        [{cmd: "Search", action: 0, param: {Search: {channel: $c, onlyStatus: $s, streamType: "main", StartTime: ($d | borne), EndTime: ($f | borne)}}}]')"
}
IFS="$SEP" read -r debut fin < <(jq -r '.Time | [(if .mon == 1 then [.year - 1, 12] else [.year, .mon - 1] end + [1, 0, 0, 0] | tojson), ([.year, .mon, .day, 23, 59, 59] | tojson)] | join("\u001f")' <<< "$valeurs")
wait $! || lecture_ratee
chercher 1 "$debut" "$fin"
if [[ "$(jq -r '.[0].code' <<< "$trouvailles")" != "0" ]]; then
    signaler $CRITICAL "clips illisibles, carte absente ou en panne ($(jq -r '.[0].error.detail // "sans motif"' <<< "$trouvailles" | cut -c1-80))"
else
    # Dernier jour marqué « 1 » dans les tables mensuelles
    jour=$(jq -r '[.[0].value.SearchResult.Status[]? | . as $m | (.table | tostring | rindex("1")) as $r | select($r != null) | [$m.year, $m.mon, $r + 1]] | max // empty | tojson' <<< "$trouvailles")
    if [[ -z "$jour" ]]; then signaler $CRITICAL "aucun clip depuis le début du mois dernier"
    else
        # La réponse peut être tronquée : reprendre après le dernier clip rendu
        depuis="[0,0,0]"; dernier=""
        for _ in 1 2 3 4 5 6; do
            chercher 0 "$(jq -c --argjson h "$depuis" '. + $h' <<< "$jour")" "$(jq -c '. + [23, 59, 59]' <<< "$jour")"
            IFS="$SEP" read -r nombre borne < <(jq -r '[.[0].value.SearchResult.File[]?.EndTime | [.year, .mon, .day, .hour, .min, .sec]] | [(length | tostring), (max // "" | if . == "" then "" else tojson end)] | join("\u001f")' <<< "$trouvailles")
            wait $! || lecture_ratee
            [[ -z "$borne" || "$borne" == "$dernier" ]] && break
            dernier=$borne
            (( nombre < 30 )) && break
            depuis=$(jq -c '.[3:6]' <<< "$borne")
        done
        if [[ -z "$dernier" ]]; then signaler $UNKNOWN "clips annoncés le $(jq -r '"\(.[2])/\(.[1])"' <<< "$jour") mais introuvables"
        else
            age=$(jq -r --argjson d "$dernier" 'def instant: [.[0], .[1] - 1, .[2], .[3], .[4], .[5], 0, 0] | mktime;
                [(.Time | [.year, .mon, .day, .hour, .min, .sec] | instant) - ($d | instant), 0] | max' <<< "$valeurs")
            alerte_w=""; alerte_c=""
            [[ -n "$age_warn" ]] && alerte_w=$((${age_warn%.*} * 3600))
            [[ -n "$age_crit" ]] && alerte_c=$((${age_crit%.*} * 3600))
            if [[ -n "$alerte_c" ]] && (( age > alerte_c )); then signaler $CRITICAL "dernier clip il y a $(duree "$age")"
            elif [[ -n "$alerte_w" ]] && (( age > alerte_w )); then signaler $WARNING "dernier clip il y a $(duree "$age")"; fi
            mesure age_dernier_clip "$age" s "$alerte_w" "$alerte_c"
        fi
    fi
fi
conclure "dernier clip il y a $(duree "${age:-0}"), enregistrement sur : ${plages//,/, }${detections:+, détections actives : ${detections//,/, }}"
