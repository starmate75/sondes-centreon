#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_zigbee2mqtt.sh
# Description : Surveille Zigbee2MQTT par son courtier MQTT : passerelle,
#               appareils perdus, signal, piles et appairage laissé ouvert
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_zigbee2mqtt.sh <ip> [-p <n>] [-b <valeur>] [-w <n>]
#               [-c <n>] [-l <n>] [-P <n>] [-e <n>] [-E <valeur>] [-C <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un capteur Zigbee perdu ne se signale pas : il se tait. Zigbee2MQTT le sait
# s'il suit la présence de ses appareils, encore faut-il aller lire le sujet
# correspondant.
#
# La présence se règle dans Zigbee2MQTT (Paramètres > Disponibilité). Signal et
# piles ne sont lus que pour les appareils dont les messages sont retenus
# (option « retain »).
#
# Contrôles :
#   - Courtier injoignable ou accès refusé → CRITICAL ou UNKNOWN
#   - Passerelle arrêtée → CRITICAL
#   - Appareils perdus, selon -w et -c ; suivi de présence inactif → dit dans
#     la sortie
#   - Appairage ouvert → WARNING : n'importe quel appareil peut rejoindre le
#     réseau
#   - Redémarrage demandé, appareil dont l'interrogation a échoué → WARNING
#   - Signal faible et pile faible → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/zigbee2mqtt_credentials.conf
# ; facultatif) :
#   MQTT_UTILISATEUR="supervision"
#   MQTT_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_zigbee2mqtt.sh 192.0.2.10
#
#   Deuxième passerelle sur le même courtier :
#   ./check_zigbee2mqtt.sh 192.0.2.10 -b zigbee2mqtt-garage
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_zigbee2mqtt.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=1883
base="zigbee2mqtt"
perdus_warn=1
perdus_crit=""
signal_warn=20
pile_warn=15
ecoute=4
exclusion=""
fichier_creds="/etc/centreon/zigbee2mqtt_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Zigbee2MQTT (premier argument)
  -p  Port (défaut 1883)
  -b  Sujet de base (défaut zigbee2mqtt)
  -w  Appareils perdus, WARNING (défaut 1)
  -c  Appareils perdus, CRITICAL (défaut : aucun)
  -l  Qualité du signal de 0 à 255, WARNING en dessous (défaut 20)
  -P  Pile en %, WARNING en dessous (défaut 15)
  -e  Durée d'écoute des messages retenus en secondes (défaut 4)
  -E  Expression régulière des appareils à ignorer
  -C  Fichier d'identifiants (défaut
      /etc/centreon/zigbee2mqtt_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:b:w:c:l:P:e:E:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        b) base="$OPTARG" ;;
        w) perdus_warn="$OPTARG" ;;
        c) perdus_crit="$OPTARG" ;;
        l) signal_warn="$OPTARG" ;;
        P) pile_warn="$OPTARG" ;;
        e) ecoute="$OPTARG" ;;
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
for nombre in port perdus_warn perdus_crit signal_warn pile_warn ecoute delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in mosquitto_sub jq; do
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

prefixe="Zigbee2MQTT ${hote}"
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

# mosquitto_sub lit ses options dans ce fichier : le mot de passe reste hors de
# la liste des processus
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$dossier"' EXIT
[[ -n "${MQTT_UTILISATEUR:-}" ]] && printf -- '-u %s\n-P %s\n' "$MQTT_UTILISATEUR" "${MQTT_MOT_DE_PASSE:-}" > "${dossier}/mosquitto_sub"
XDG_CONFIG_HOME="$dossier" mosquitto_sub -h "$hote" -p "$port" --retained-only -W "${ecoute%.*}" -F '%t\t%p' -t "${base}/#" > "${dossier}/messages" 2> "${dossier}/erreurs"
retour=$?
# 27 : fin de l'écoute, le cas normal
if (( retour != 27 && retour != 0 )); then
    motif=$(tail -1 "${dossier}/erreurs" | tr '|' '/' | cut -c1-120)
    case $motif in
        *uthori*|*"bad user name"*) echo "UNKNOWN - ${prefixe} : accès refusé par le courtier (${motif})"; exit $UNKNOWN ;;
    esac
    echo "CRITICAL - ${prefixe} : courtier MQTT injoignable (${motif:-code ${retour}})"
    exit $CRITICAL
fi
message() { awk -F'\t' -v s="${base}/$1" '$1 == s { sub(/^[^\t]*\t/, ""); print; exit }' "${dossier}/messages"; }
passerelle=$(message bridge/state)
[[ -z "$passerelle" ]] && { echo "UNKNOWN - ${prefixe} : aucun message sous « ${base}/ » (sujet de base, ou droits de lecture du compte)"; exit $UNKNOWN; }
# Les anciennes versions publient « online » sans JSON
passerelle=$(jq -r '.state? // .' <<< "$passerelle" 2>/dev/null || echo "$passerelle")
if [[ "$passerelle" != "online" ]]; then signaler $CRITICAL "passerelle arrêtée (${passerelle})"; conclure ""; fi
infos=$(message bridge/info)
IFS="$SEP" read -r version ouvert redemarrer < <(jq -r '[(.version // "?"), (.permit_join // false), (.restart_required // false)] | map(tostring) | join("\u001f")' <<< "${infos:-{\}}")
wait $! || lecture_ratee
[[ "$ouvert" == "true" ]] && signaler $WARNING "appairage ouvert"
[[ "$redemarrer" == "true" ]] && signaler $WARNING "redémarrage nécessaire pour appliquer les réglages"
appareils=$(message bridge/devices)
jq -e 'type == "array"' <<< "$appareils" >/dev/null 2>&1 || lecture_ratee

declare -A presence=() etats=()
while IFS=$'\t' read -r sujet contenu; do
    sujet=${sujet#"${base}/"}
    case $sujet in
        bridge/*) ;;
        */availability) presence[${sujet%/availability}]=$(jq -r '.state? // .' <<< "$contenu" 2>/dev/null || echo "$contenu") ;;
        *) etats[$sujet]=$contenu ;;
    esac
done < "${dossier}/messages"
total=0; perdus=0; listes=""; signal_min=""; pile_min=""
while IFS="$SEP" read -r nom interrogation; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ "$interrogation" == "false" ]] && signaler $WARNING "${nom} : interrogation inachevée, appareil inutilisable"
    if [[ "${presence[$nom]:-}" == "offline" ]]; then
        perdus=$((perdus + 1)); (( perdus <= 6 )) && listes+=", ${nom}"
        continue
    fi
    [[ -z "${etats[$nom]:-}" ]] && continue
    IFS="$SEP" read -r signal pile < <(jq -r '[(.linkquality? // ""), (.battery? // "")] | map(tostring) | join("\u001f")' <<< "${etats[$nom]}")
    wait $! || lecture_ratee
    if [[ "$signal" =~ ^[0-9.]+$ ]]; then
        comparer_bas "$signal" "$signal_warn" "" "${nom} : signal à ${signal}"
        [[ -z "$signal_min" || ${signal%.*} -lt ${signal_min%.*} ]] && signal_min=$signal
    fi
    if [[ "$pile" =~ ^[0-9.]+$ ]]; then
        comparer_bas "$pile" "$pile_warn" "" "${nom} : pile à ${pile} %"
        [[ -z "$pile_min" || ${pile%.*} -lt ${pile_min%.*} ]] && pile_min=$pile
    fi
done < <(jq -r '.[] | select(.type != "Coordinator" and .disabled != true) | [.friendly_name, (if .interview_state == "FAILED" or (.interview_completed == false and .interviewing != true) then "false" else "true" end)] | join("\u001f")' <<< "$appareils")
wait $! || lecture_ratee
comparer "$perdus" "$perdus_warn" "$perdus_crit" "${perdus} appareil(s) perdu(s) : ${listes#, }"
mesure appareils "$total"
mesure appareils_perdus "$perdus" "" "$perdus_warn" "$perdus_crit"
[[ -n "$signal_min" ]] && mesure signal_le_plus_faible "$signal_min" "" "$signal_warn"
[[ -n "$pile_min" ]] && mesure pile_la_plus_faible "$pile_min" % "$pile_warn"
suivi=", tous présents"
(( total > 0 && ${#presence[@]} == 0 )) && suivi=", présence non suivie (à activer dans Zigbee2MQTT)"
conclure "version ${version}, ${total} appareil(s)${suivi}"
