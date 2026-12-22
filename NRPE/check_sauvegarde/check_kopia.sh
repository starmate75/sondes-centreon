#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kopia.sh
# Description : Surveille les sauvegardes Kopia : âge du dernier instantané de
#               chaque source, fichiers en erreur et entretien du dépôt
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kopia.sh [-f <valeur>] [-s <valeur>] [-w <n>] [-c <n>]
#               [-m <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'entretien de Kopia n'est fait que par un seul compte, désigné propriétaire.
# Si cette machine disparaît, les sauvegardes continuent, mais rien n'est plus
# jamais effacé et le dépôt grossit sans fin.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte propriétaire de
# la configuration Kopia
#
# Contrôles :
#   - instantané le plus récent d'une source plus vieux que -w / -c heures
#     (défaut 26 / 50)
#   - dernier instantané avec des fichiers illisibles → WARNING ; incomplet →
#     CRITICAL
#   - entretien complet en retard de plus de -m jours (défaut 7) → WARNING
#   - aucune source → CRITICAL
#
# Fichier d'identifiants (-C, défaut /etc/centreon/kopia_credentials.conf) :
#   KOPIA_PASSWORD="mot de passe du dépôt"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une machine d'un dépôt partagé :
#   ./check_kopia.sh -s '@srv-exemple:' -w 30
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kopia]=/usr/bin/sudo /usr/lib/nagios/plugins/check_kopia.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

configuration=""
source=""
seuil_warning=26
seuil_critical=50
entretien=7
fichier_creds="/etc/centreon/kopia_credentials.conf"
delai=30
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier de configuration du dépôt (défaut : celui du compte)
  -s  Expression régulière des sources à surveiller, au format
      compte@machine:chemin (défaut : toutes)
  -w  Âge du dernier instantané avant WARNING, en heures (défaut 26)
  -c  Âge du dernier instantané avant CRITICAL, en heures (défaut 50)
  -m  Retard de l'entretien complet avant WARNING, en jours (défaut 7)
  -C  Fichier d'identifiants (défaut /etc/centreon/kopia_credentials.conf)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:s:w:c:m:C:t:h" opt; do
    case $opt in
        f) configuration="$OPTARG" ;;
        s) source="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) entretien="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical entretien delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kopia jq timeout; do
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
[[ -n "${KOPIA_PASSWORD:-}" ]] || { echo "UNKNOWN - KOPIA_PASSWORD absent de ${fichier_creds}"; exit $UNKNOWN; }

prefixe="Kopia"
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

exiger_root
export KOPIA_PASSWORD KOPIA_CHECK_FOR_UPDATES=false
options=(); [[ -n "$configuration" ]] && options+=("--config-file=${configuration}")
executer brut kopia "${options[@]}" snapshot list --all --json --incomplete
jq -e 'type == "array"' <<< "$brut" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : réponse illisible"; exit $UNKNOWN; }
total=0; doyen=0; erreurs=0
while IFS="$SEP" read -r nom fin incomplet rates taille; do
    [[ -z "$nom" ]] && continue
    [[ -n "$source" && ! "$nom" =~ $source ]] && continue
    total=$((total + 1)); age_h=$(( ($(date +%s) - $(date -d "$fin" +%s)) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernier instantané il y a $(duree $((age_h * 3600)))"
    [[ -n "$incomplet" ]] && signaler $CRITICAL "${nom} : dernier instantané incomplet (${incomplet})"
    erreurs=$((erreurs + rates)); (( rates > 0 )) && signaler $WARNING "${nom} : ${rates} fichier(s) illisible(s)"
    (( taille == 0 )) && signaler $CRITICAL "${nom} : dernier instantané vide"
done < <(jq -r 'group_by([.source.userName, .source.host, .source.path])[] | (max_by(.startTime)) as $d | (map(select((.incomplete // "") == "")) | max_by(.startTime) // $d) as $b
    | [$d.source.userName + "@" + $d.source.host + ":" + $d.source.path, ($b.endTime // $b.startTime), (if ($d.incomplete // "") != "" and $d.incomplete != "checkpoint" then $d.incomplete else "" end), (($b.stats.errorCount // 0) + ($b.stats.ignoredErrorCount // 0)), ($b.stats.totalSize // $b.rootEntry.summ.size // 0)] | map(tostring) | join("\u001f")' <<< "$brut")
wait $! || lecture_ratee
(( total > 0 )) || { signaler $CRITICAL "aucun instantané${source:+ pour « ${source} »}"; conclure ""; }
executer soin kopia "${options[@]}" maintenance info --json
prevu=$(jq -r 'if .full.enabled then .schedule.nextFullMaintenance // empty else empty end' <<< "$soin" 2>/dev/null)
if [[ -z "$prevu" ]]; then signaler $WARNING "entretien complet du dépôt désactivé"
else retard=$(( ($(date +%s) - $(date -d "$prevu" +%s)) / 86400 )); comparer "$retard" "$entretien" "" "entretien complet en retard de ${retard} j (propriétaire : $(jq -r '.owner' <<< "$soin"))"; fi
mesure sources "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
mesure fichiers_en_erreur "$erreurs" "" 1
conclure "${total} source(s), instantané le plus ancien de ${doyen} h, entretien à jour"
