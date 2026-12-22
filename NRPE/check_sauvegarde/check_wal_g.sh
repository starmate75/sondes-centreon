#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wal_g.sh
# Description : Contrôle les sauvegardes WAL-G vers un stockage objet :
#               dernière sauvegarde de base, et journaux de transactions sans
#               trou
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_wal_g.sh [-f <valeur>] [-u <valeur>] [-w <n>] [-c <n>]
#               [-W] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un seul journal de transactions manquant dans la chaîne, et la restauration
# s'arrête à cet endroit, même si toutes les sauvegardes suivantes sont là. «
# wal-verify integrity » compare ce qui est stocké à ce que le serveur a
# produit.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte postgres
#
# Contrôles :
#   - dernière sauvegarde plus vieille que -w / -c heures (défaut 26 / 50), ou
#     aucune → CRITICAL
#   - journal manquant dans la chaîne → CRITICAL ; en cours d'envoi en trop
#     grand nombre → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Compte postgres et configuration dédiée :
#   ./check_wal_g.sh -u postgres -f /etc/wal-g.json -t 45
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_wal_g]=/usr/bin/sudo /usr/lib/nagios/plugins/check_wal_g.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

configuration=""
compte=""
seuil_warning=26
seuil_critical=50
sans_journaux=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -f  Fichier de configuration de WAL-G (défaut : ~/.walg.json ou les variables
      d'environnement)
  -u  Compte qui exécute wal-g (défaut : celui de la sonde)
  -w  Âge de la dernière sauvegarde avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière sauvegarde avant CRITICAL, en heures (défaut 50)
  -W  Ne pas vérifier la continuité des journaux (qui demande une connexion à
      PostgreSQL)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "f:u:w:c:Wt:h" opt; do
    case $opt in
        f) configuration="$OPTARG" ;;
        u) compte="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        W) sans_journaux=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in wal-g jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="WAL-G"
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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
appeler=(wal-g); [[ -n "$configuration" ]] && appeler+=(--config "$configuration")
[[ -n "$compte" && "$compte" != "$(id -un)" ]] && appeler=(runuser -u "$compte" -- "${appeler[@]}")
codes_admis="0|1"; executer brut "${appeler[@]}" backup-list --detail --json
if ! jq -e 'type == "array"' <<< "$brut" >/dev/null 2>&1; then
    grep -qi 'no backups found' "$journal_erreurs" <<< "$brut" || { echo "UNKNOWN - ${prefixe} : $(grep -iE 'error|fatal' "$journal_erreurs" | head -n 1 | sed -E 's/^.*(ERROR|FATAL): *//I' | cut -c1-160)"; exit $UNKNOWN; }
    brut='[]'
fi
IFS="$SEP" read -r nombre derniere taille nom < <(jq -r '[length, ([.[] | .finish_time // .time] | max // ""), (max_by(.finish_time // .time) | .compressed_size // 0), (max_by(.finish_time // .time) | .backup_name // "")] | map(tostring) | join("\u001f")' <<< "$brut")
wait $! || lecture_ratee
(( ${nombre:-0} > 0 )) || { signaler $CRITICAL "aucune sauvegarde dans le stockage"; conclure ""; }
age_h=$(( ($(date +%s) - $(date -d "$derniere" +%s)) / 3600 ))
comparer "$age_h" "$seuil_warning" "$seuil_critical" "dernière sauvegarde il y a $(duree $((age_h * 3600)))"
suite=""
if (( sans_journaux == 0 )); then
    executer verif "${appeler[@]}" wal-verify integrity --json
    situation=$(jq -r '.integrity.status // empty' <<< "$verif" 2>/dev/null)
    perdus=$(jq -r '[.integrity.details[]? | select(.status == "MISSING_LOST") | .segments_count] | add // 0' <<< "$verif" 2>/dev/null); attente=$(jq -r '[.integrity.details[]? | select(.status | test("DELAYED|UPLOADING")) | .segments_count] | add // 0' <<< "$verif" 2>/dev/null)
    case $situation in
        OK) suite=", journaux sans trou" ;;
        WARNING) signaler $WARNING "${attente} journal(aux) en retard d'envoi"; ;;
        FAILURE) signaler $CRITICAL "${perdus} journal(aux) manquant(s) : $(jq -r 'first(.integrity.details[]? | select(.status == "MISSING_LOST") | .start_segment)' <<< "$verif")" ;;
        *) signaler $UNKNOWN "continuité des journaux non vérifiée" ;;
    esac
    mesure journaux_manquants "${perdus:-0}" "" "" 1
fi
mesure sauvegardes "$nombre"
mesure age_derniere "$age_h" "h" "$seuil_warning" "$seuil_critical"
mesure taille_derniere "$((taille / 1048576))" "Mo"
conclure "${nombre} sauvegarde(s), la dernière il y a ${age_h} h ($(octets "$taille"))${suite}"
