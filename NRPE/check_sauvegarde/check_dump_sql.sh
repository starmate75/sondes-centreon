#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dump_sql.sh
# Description : Ouvre le dernier export de base (mysqldump, pg_dump, mongodump,
#               SQLite) et vérifie qu'il est entier, au lieu de regarder
#               seulement sa date
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_dump_sql.sh [-d <valeur>] [-w <n>] [-c <n>] [-m <n>]
#               [-g <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# « mysqldump | gzip » rend un code de succès même quand mysqldump a échoué :
# on garde des mois d'archives de vingt octets, ou coupées au milieu d'une
# table. Un export complet se reconnaît à sa dernière ligne, que l'outil
# n'écrit qu'à la fin.
#
# Compressions reconnues : gzip, bzip2, xz, zstd. L'export est relu en entier :
# prévoir -t sur les gros volumes.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# exports
#
# Contrôles :
#   - dernier export plus vieux que -w / -c heures (défaut 26 / 50), ou aucun →
#     CRITICAL
#   - fin manquante (« Dump completed », « PostgreSQL database dump complete »)
#     → CRITICAL
#   - archive compressée illisible, format pg_dump -Fc non relisible → CRITICAL
#   - moins de -m tables (défaut 1) ou de -g Ko → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Export quotidien d'une base de 40 tables :
#   ./check_dump_sql.sh -d '/srv/sauvegardes/boutique-*.sql.gz' -m 40 -t 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_dump_sql]=/usr/bin/sudo /usr/lib/nagios/plugins/check_dump_sql.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
seuil_warning=26
seuil_critical=50
tables=1
taille=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Fichiers d'export, motif accepté entre apostrophes (obligatoire)
  -w  Âge du dernier export avant WARNING, en heures (défaut 26)
  -c  Âge du dernier export avant CRITICAL, en heures (défaut 50)
  -m  Tables attendues dans l'export (défaut 1)
  -g  Taille minimale, en Ko (facultatif)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "d:w:c:m:g:t:h" opt; do
    case $opt in
        d) motif="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        m) tables="$OPTARG" ;;
        g) taille="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical tables taille delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Export de base"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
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
[[ -n "$motif" ]] || { echo "UNKNOWN - ${prefixe} : préciser les fichiers avec -d"; exit $UNKNOWN; }
fichier=$(compgen -G "$motif" | xargs -r -d '\n' ls -td 2>/dev/null | head -n 1)
if [[ -z "$fichier" ]]; then
    dossier=$(dirname "$motif"); [[ "$dossier" != *"*"* && -d "$dossier" && ! ( -r "$dossier" && -x "$dossier" ) ]] && { echo "UNKNOWN - ${prefixe} : ${dossier} illisible par $(id -un)"; exit $UNKNOWN; }
    signaler $CRITICAL "aucun export (${motif})"; conclure ""
fi
[[ -r "$fichier" ]] || { echo "UNKNOWN - ${prefixe} : ${fichier} illisible par $(id -un)"; exit $UNKNOWN; }
nom=${fichier##*/}; poids=$(stat -c %s "$fichier"); age_h=$(( ($(date +%s) - $(stat -c %Y "$fichier")) / 3600 ))
comparer "$age_h" "$seuil_warning" "$seuil_critical" "dernier export il y a $(duree $((age_h * 3600)))"
[[ -n "$taille" ]] && LC_ALL=C awk -v p="$poids" -v m="$taille" 'BEGIN { exit !(p < m * 1024) }' && signaler $CRITICAL "${nom} : $(octets "$poids") seulement"
case $(od -An -t x1 -N 6 "$fichier" | tr -d ' ') in
    1f8b*) ouvrir=(gzip -dc) ;; 425a68*) ouvrir=(bzip2 -dc) ;; fd377a585a00) ouvrir=(xz -dc) ;; 28b52ffd*) ouvrir=(zstd -dcq) ;; *) ouvrir=(cat) ;;
esac
command -v "${ouvrir[0]}" >/dev/null 2>&1 || { echo "UNKNOWN - ${ouvrir[0]} introuvable"; exit $UNKNOWN; }
debut=$(timeout "$delai" "${ouvrir[@]}" "$fichier" 2>/dev/null | head -c 5 | tr -d '\0'); n=0; genre=""; 
if [[ "$debut" == "PGDMP" ]]; then
    genre="pg_dump"; command -v pg_restore >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : pg_restore introuvable, ${nom} non vérifiable"; exit $UNKNOWN; }
    # Relire tout le contenu, pas seulement le sommaire placé en tête
    n=$(set -o pipefail; timeout "$delai" "${ouvrir[@]}" "$fichier" 2>/dev/null | timeout "$delai" pg_restore -f - 2>/dev/null | grep -c '^CREATE TABLE '; exit "${PIPESTATUS[1]}"); code=$?
    (( code == 124 )) && { echo "UNKNOWN - ${prefixe} : relecture de ${nom} interrompue après ${delai} s (augmenter -t)"; exit $UNKNOWN; }
    (( code != 0 )) && signaler $CRITICAL "${nom} : contenu illisible par pg_restore, export tronqué"
elif [[ "$debut" == "SQLit" ]]; then
    genre="SQLite"; command -v sqlite3 >/dev/null 2>&1 || { echo "UNKNOWN - sqlite3 introuvable"; exit $UNKNOWN; }
    [[ "${ouvrir[0]}" == "cat" ]] || { echo "UNKNOWN - ${prefixe} : base SQLite compressée, non vérifiable sans copie"; exit $UNKNOWN; }
    verdict=$(timeout "$delai" sqlite3 -readonly "$fichier" 'PRAGMA quick_check(1)' 2>&1 | head -n 1); [[ "$verdict" == "ok" ]] || signaler $CRITICAL "${nom} : base abîmée (${verdict:0:100})"
    n=$(timeout "$delai" sqlite3 -readonly "$fichier" "SELECT count(*) FROM sqlite_master WHERE type = 'table'" 2>/dev/null)
else
    resume=$(timeout "$delai" "${ouvrir[@]}" "$fichier" 2>/dev/null | LC_ALL=C awk '/^CREATE (UNLOGGED |FOREIGN |TEMPORARY )?TABLE / { n++ } /^-- (Dump completed|PostgreSQL database( cluster)? dump complete)/ { f = 1 } /^-- (MySQL|MariaDB) dump|^\/\*M?!999999/ { g = "mysqldump" } /^-- PostgreSQL database/ { g = "pg_dump" } END { print n + 0, f + 0, g }'; echo "${PIPESTATUS[0]}")
    read -r n fini genre <<< "$(head -n 1 <<< "$resume")"; code=$(tail -n 1 <<< "$resume")
    (( code == 124 )) && { echo "UNKNOWN - ${prefixe} : relecture de ${nom} interrompue après ${delai} s (augmenter -t)"; exit $UNKNOWN; }
    (( code != 0 )) && signaler $CRITICAL "${nom} : archive compressée tronquée ou abîmée"
    if [[ -z "$genre" ]]; then (( code == 0 )) && signaler $CRITICAL "${nom} : ce n'est pas un export de base reconnu"
    elif (( fini == 0 )); then signaler $CRITICAL "${nom} : export coupé avant la fin"; fi
fi
LC_ALL=C awk -v a="${n:-0}" -v b="$tables" 'BEGIN { exit !(a < b) }' && signaler $CRITICAL "${nom} : ${n:-0} table(s) pour ${tables} attendue(s)"
mesure age_export "$age_h" "h" "$seuil_warning" "$seuil_critical"
mesure taille "$((poids / 1024))" "Ko"
mesure tables "${n:-0}" "" "" "${tables}:"
conclure "${nom} entier (${genre}), ${n} table(s), $(octets "$poids"), il y a ${age_h} h"
