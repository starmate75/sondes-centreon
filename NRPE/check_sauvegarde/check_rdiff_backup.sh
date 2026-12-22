#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rdiff_backup.sh
# Description : Contrôle un dépôt rdiff-backup : dernière session, erreurs,
#               session inachevée et volume échangé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_rdiff_backup.sh [-d <valeur>] [-w <n>] [-c <n>]
#               [-e <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une session coupée laisse deux marqueurs « current_mirror » dans le dépôt, et
# le passage suivant commence par tout annuler avant de repartir. Sur un gros
# dépôt, ce retour en arrière dure des heures et recommence chaque nuit. Aucun
# appel à rdiff-backup : la sonde lit les fichiers du dépôt.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit le
# dépôt
#
# Contrôles :
#   - dernière session plus vieille que -w / -c heures (défaut 26 / 50)
#   - session inachevée → CRITICAL, sauf si elle tourne encore
#   - fichiers en erreur ≥ -e (défaut 1) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un dépôt par serveur :
#   ./check_rdiff_backup.sh -d '/srv/sauvegardes/*'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_rdiff_backup]=/usr/bin/sudo /usr/lib/nagios/plugins/check_rdiff_backup.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

depots=""
seuil_warning=26
seuil_critical=50
erreurs=1

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Dépôts, séparés par des virgules (obligatoire ; motif accepté)
  -w  Âge de la dernière session avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière session avant CRITICAL, en heures (défaut 50)
  -e  Fichiers en erreur avant WARNING (défaut 1)
AIDE
}

while getopts "d:w:c:e:h" opt; do
    case $opt in
        d) depots="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) erreurs="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical erreurs; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="rdiff-backup"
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
[[ -n "$depots" ]] || { echo "UNKNOWN - ${prefixe} : préciser les dépôts avec -d"; exit $UNKNOWN; }
total=0; doyen=0; rates=0; change=0
while IFS= read -r d; do
    [[ -z "$d" ]] && continue
    b="${d%/}/rdiff-backup-data"; nom=$(basename "$d")
    if [[ ! -d "$b" ]]; then [[ "$depots" == *"*"* ]] || signaler $CRITICAL "${d} n'est pas un dépôt rdiff-backup"; continue; fi
    [[ -r "$b" && -x "$b" ]] || { signaler $UNKNOWN "${nom} : illisible par $(id -un)"; continue; }
    total=$((total + 1))
    if (( $(find "$b" -maxdepth 1 -name 'current_mirror.*.data' | wc -l) > 1 )); then
        pgrep -x rdiff-backup >/dev/null && continue
        signaler $CRITICAL "${nom} : dernière session inachevée (rdiff-backup regress)"
    fi
    s=$(find "$b" -maxdepth 1 -name 'session_statistics.*.data' -printf '%f\n' | sort | tail -n 1)
    [[ -n "$s" ]] || { signaler $CRITICAL "${nom} : aucune session achevée"; continue; }
    fin=$(awk '$1 == "EndTime" { printf "%d", $2 }' "${b}/${s}"); n=$(awk '$1 == "Errors" { print $2 }' "${b}/${s}"); v=$(awk '$1 == "TotalDestinationSizeChange" { print $2 }' "${b}/${s}")
    age_h=$(( ($(date +%s) - ${fin:-0}) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    rates=$((rates + ${n:-0})); change=$((change + ${v:-0}))
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernière session il y a $(duree $((age_h * 3600)))"
    comparer "${n:-0}" "$erreurs" "" "${nom} : ${n} fichier(s) en erreur"
done < <(tr ',' '\n' <<< "$depots" | while IFS= read -r m; do compgen -G "$m" || echo "$m"; done)
if (( total == 0 && ${#problemes[@]} == 0 )); then echo "UNKNOWN - ${prefixe} : aucun dépôt trouvé"; exit $UNKNOWN; fi
mesure depots "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
mesure fichiers_en_erreur "$rates" "" "$erreurs"
mesure volume_ajoute "$((change / 1048576))" "Mo"
conclure "${total} dépôt(s), session la plus ancienne il y a ${doyen} h, $(octets "$(( change > 0 ? change : 0 ))") ajoutés"
