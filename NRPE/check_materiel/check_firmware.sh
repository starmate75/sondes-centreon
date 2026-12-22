#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_firmware.sh
# Description : Liste les micrologiciels (carte mère, disque, dock, contrôleur)
#               pour lesquels une mise à jour est publiée par le constructeur
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_firmware.sh [-E <valeur>] [-j <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# apt et dnf ne mettent à jour que le système. Le BIOS, les disques et les
# stations d'accueil passent par LVFS, où les constructeurs publient leurs
# correctifs ; la sonde lit le catalogue local, sans rien télécharger ni
# installer.
#
# Droits : root, donc sudo dans la commande NRPE ; sinon certains composants ne
# sont pas lus
#
# Contrôles :
#   - mise à jour urgente (criticité haute ou critique) → CRITICAL ; autre mise
#     à jour → WARNING
#   - catalogue plus vieux que -j jours (défaut 30) → WARNING :
#     fwupd-refresh.timer arrêté
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Laisser de côté la station d'accueil :
#   ./check_firmware.sh -E 'Dock'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_firmware]=/usr/bin/sudo /usr/lib/nagios/plugins/check_firmware.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
jours=30
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des composants à ignorer
  -j  Âge maximum du catalogue LVFS, en jours (défaut 30)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "E:j:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in fwupdmgr jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Micrologiciels"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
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

exiger_root
export LC_ALL=C.UTF-8
codes_admis="0|1|2"
executer composants fwupdmgr get-devices --json
jq -e '.Devices | type == "array"' <<< "$composants" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : réponse illisible"; exit $UNKNOWN; }
total=$(jq '.Devices | length' <<< "$composants"); gerables=$(jq '[.Devices[] | select((.Flags // []) | index("updatable"))] | length' <<< "$composants")
executer rapport fwupdmgr get-updates --json --no-metadata-check
attente=0; urgentes=0
while IFS="$SEP" read -r nom actuelle nouvelle urgence; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    attente=$((attente + 1)); texte="${nom} : ${actuelle} → ${nouvelle}"
    if [[ "$urgence" =~ ^(high|critical)$ ]]; then urgentes=$((urgentes + 1)); signaler $CRITICAL "$texte (urgente)"; else signaler $WARNING "$texte"; fi
done < <(jq -r '.Devices[]? | select((.Releases // []) | length > 0) | [.Name, .Version, .Releases[0].Version, (.Releases[0].Urgency // "")] | map(tostring) | join("\u001f")' <<< "$rapport" 2>/dev/null)
wait $! || lecture_ratee
catalogue=$(find /var/lib/fwupd/metadata /var/lib/fwupd/remotes.d /var/cache/fwupd -type f \( -name '*.xz' -o -name '*.zst' -o -name '*.gz' -o -name '*.jcat' \) -printf '%T@\n' 2>/dev/null | sort -rn | head -n 1)
if [[ -z "$catalogue" ]]; then signaler $UNKNOWN "catalogue LVFS jamais téléchargé (fwupdmgr refresh)"; age=0
else age=$(( ($(date +%s) - ${catalogue%.*}) / 86400 )); comparer "$age" "$jours" "" "catalogue LVFS vieux de ${age} j (fwupd-refresh.timer)"; fi
mesure composants "$total"
mesure composants_gerables "$gerables"
mesure mises_a_jour "$attente" "" 1
mesure mises_a_jour_urgentes "$urgentes" "" "" 1
conclure "${total} composant(s) dont ${gerables} pris en charge, à jour"
