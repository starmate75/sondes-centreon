#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_snapraid.sh
# Description : Surveille une grappe SnapRAID : âge de la dernière
#               synchronisation, fichiers non protégés, blocs en erreur et part
#               relue récemment
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_snapraid.sh [-f <valeur>] [-w <n>] [-c <n>] [-s <n>]
#               [-D <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La parité de SnapRAID est une photo : tout ce qui a changé depuis la dernière
# synchronisation n'est pas protégé, et les fichiers supprimés entre-temps
# affaiblissent même les autres. Sans tâche planifiée, rien ne se passe.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - dernière synchronisation plus vieille que -w / -c jours (défaut 2 / 7),
#     ou inachevée → CRITICAL
#   - blocs en erreur → CRITICAL
#   - blocs les plus anciens relus il y a plus de -s jours (défaut 60) →
#     WARNING
#   - avec -D, écarts depuis la synchronisation ≥ -D → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec le compte des fichiers non protégés :
#   ./check_snapraid.sh -D 500 -t 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_snapraid]=/usr/bin/sudo /usr/lib/nagios/plugins/check_snapraid.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

configuration="/etc/snapraid.conf"
seuil_warning=2
seuil_critical=7
scrub=60
differences=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier de configuration (défaut /etc/snapraid.conf)
  -w  Âge de la synchronisation avant WARNING, en jours (défaut 2)
  -c  Âge de la synchronisation avant CRITICAL, en jours (défaut 7)
  -s  Âge du bloc le moins récemment relu, en jours, avant WARNING (défaut 60)
  -D  Fichiers ajoutés, modifiés ou supprimés avant WARNING (facultatif, plus
      long)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:w:c:s:D:t:h" opt; do
    case $opt in
        f) configuration="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) scrub="$OPTARG" ;;
        D) differences="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical scrub differences delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snapraid timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="SnapRAID"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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
[[ -r "$configuration" ]] || { echo "UNKNOWN - ${prefixe} : ${configuration} introuvable"; exit $UNKNOWN; }
contenu=$(awk '$1 == "content" { sub(/^content +/, ""); print }' "$configuration" | while read -r f; do [[ -f "$f" ]] && stat -c '%Y' "$f"; done | sort -rn | head -1)
[[ -n "$contenu" ]] || { signaler $CRITICAL "jamais synchronisé (aucun fichier content)"; conclure ""; }
executer rapport snapraid -c "$configuration" status
total=$(awk '/^ *[0-9]+ .*%/ { d++ } END { print d + 0 }' <<< "$rapport")
grep -qiE 'sync (is )?in progress|not fully synced|interrupted' <<< "$rapport" && ! grep -qi 'no sync is in progress' <<< "$rapport" && signaler $CRITICAL "dernière synchronisation inachevée"
grep -qi 'no error detected' <<< "$rapport" || { erreurs=$(grep -iE 'error|danger' <<< "$rapport" | head -1 | cut -c1-140); [[ -n "$erreurs" ]] && signaler $CRITICAL "$erreurs"; }
age=$(( ($(date +%s) - contenu) / 86400 ))
comparer "$age" "$seuil_warning" "$seuil_critical" "dernière synchronisation ou relecture il y a ${age} j"
vieux=$(sed -nE 's/.*oldest block was scrubbed ([0-9]+) days ago.*/\1/p' <<< "$rapport"); vieux=${vieux:-0}
comparer "$vieux" "$scrub" "" "blocs les plus anciens relus il y a ${vieux} j"
if [[ -n "$differences" ]]; then
    # Code 2 : des différences existent
    codes_admis="0|2"; executer diff snapraid -c "$configuration" diff
    ecarts=$(awk '$2 ~ /^(added|removed|updated|moved|copied|restored)$/ { s += $1 } END { print s + 0 }' <<< "$diff"); retires=$(awk '$2 == "removed" { print $1 }' <<< "$diff")
    comparer "$ecarts" "$differences" "" "${ecarts} fichier(s) changés depuis la synchronisation, dont ${retires:-0} supprimé(s)"
    mesure fichiers_changes "$ecarts" "" "$differences"
fi
mesure age_synchronisation "$age" "j" "$seuil_warning" "$seuil_critical"
mesure age_relecture "$vieux" "j" "$scrub"
mesure anomalies "${#problemes[@]}" "" 1
conclure "synchronisé il y a ${age} j, aucun bloc en erreur, relecture la plus ancienne il y a ${vieux} j"
