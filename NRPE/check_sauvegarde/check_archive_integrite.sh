#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_archive_integrite.sh
# Description : Relit en entier la dernière archive (tar, zip, 7z, gzip, xz,
#               zstd) et contrôle sa somme de contrôle si un fichier .sha256
#               l'accompagne
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_archive_integrite.sh [-d <valeur>] [-n <n>] [-c <n>]
#               [-r <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une archive se teste en la relisant, et personne ne le fait avant d'en avoir
# besoin. La sonde ne décompresse rien sur le disque. C'est long sur de gros
# volumes : une exécution par jour, avec -t adapté.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# archives
#
# Contrôles :
#   - archive illisible ou tronquée → CRITICAL
#   - somme de contrôle (.sha256, .sha512 ou .md5 à côté du fichier) différente
#     → CRITICAL
#   - moins de -n fichiers (défaut 1), ou chemin exigé par -r absent → CRITICAL
#   - archive plus vieille que -c heures (défaut 50), ou aucune → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Archive de configuration, avec un fichier témoin :
#   ./check_archive_integrite.sh -d '/srv/sauvegardes/etc-*.tar.zst' -r '^etc/fstab$' -n 500
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_archive_integrite]=/usr/bin/sudo /usr/lib/nagios/plugins/check_archive_integrite.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
fichiers=1
seuil_critical=50
contenu=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Archives, motif accepté entre apostrophes (obligatoire)
  -n  Fichiers attendus dans l'archive (défaut 1)
  -c  Âge maximum de l'archive, en heures (défaut 50)
  -r  Chemin qui doit se trouver dans l'archive (expression régulière)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "d:n:c:r:t:h" opt; do
    case $opt in
        d) motif="$OPTARG" ;;
        n) fichiers="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        r) contenu="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fichiers seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="Intégrité d'archive"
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
[[ -n "$motif" ]] || { echo "UNKNOWN - ${prefixe} : préciser les archives avec -d"; exit $UNKNOWN; }
fichier=$(compgen -G "$motif" | grep -vE '\.(sha256|sha512|md5|asc|sig)$' | xargs -r -d '\n' ls -td 2>/dev/null | head -n 1)
[[ -n "$fichier" ]] || { signaler $CRITICAL "aucune archive (${motif})"; conclure ""; }
[[ -r "$fichier" ]] || { echo "UNKNOWN - ${prefixe} : ${fichier} illisible par $(id -un)"; exit $UNKNOWN; }
nom=${fichier##*/}; poids=$(stat -c %s "$fichier"); age_h=$(( ($(date +%s) - $(stat -c %Y "$fichier")) / 3600 ))
comparer "$age_h" "" "$seuil_critical" "${nom} date d'il y a $(duree $((age_h * 3600)))"
case $nom in
    *.zip) lister=(unzip -Z1) ; tester=(unzip -tqq) ;;
    *.7z) lister=(7z l -ba -slt) ; tester=(7z t -bso0 -bsp0 -p) ;;
    *.tar|*.tar.*|*.tgz|*.txz|*.tbz2|*.tzst) lister=(tar -tf) ; tester=() ;;
    *.gz) lister=() ; tester=(gzip -t) ;; *.xz) lister=() ; tester=(xz -t) ;; *.bz2) lister=() ; tester=(bzip2 -t) ;; *.zst) lister=() ; tester=(zstd -tq) ;;
    *) echo "UNKNOWN - ${prefixe} : format de ${nom} non reconnu"; exit $UNKNOWN ;;
esac
outil=${tester[0]:-${lister[0]}}
command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
verifier() { local code=$1; (( code == 124 )) && { echo "UNKNOWN - ${prefixe} : relecture de ${nom} interrompue après ${delai} s (augmenter -t)"; exit $UNKNOWN; }; (( code != 0 )) && signaler $CRITICAL "${nom} : archive illisible ou tronquée (${outil}, code ${code})"; }
if (( ${#tester[@]} > 0 )); then timeout "$delai" "${tester[@]}" "$fichier" >/dev/null 2>&1 </dev/null; verifier $?; fi
nombre=""
if (( ${#lister[@]} > 0 )); then
    # tar lit toute l'archive pour en dresser la liste : cela vaut un test complet
    contenus=$(timeout "$delai" "${lister[@]}" "$fichier" 2>/dev/null </dev/null); code=$?; (( ${#tester[@]} == 0 )) && verifier "$code"
    [[ "$outil" == "7z" ]] && contenus=$(sed -n 's/^Path = //p' <<< "$contenus")
    nombre=$(grep -c . <<< "$contenus")
    LC_ALL=C awk -v a="$nombre" -v b="$fichiers" 'BEGIN { exit !(a < b) }' && signaler $CRITICAL "${nom} : ${nombre} fichier(s) pour ${fichiers} attendu(s)"
    [[ -n "$contenu" ]] && ! grep -qE -- "$contenu" <<< "$contenus" && signaler $CRITICAL "${nom} : aucun fichier ne correspond à ${contenu}"
    mesure fichiers "$nombre" "" "" "${fichiers}:"
fi
somme=""
for s in sha256 sha512 md5; do
    [[ -r "${fichier}.${s}" ]] || continue
    attendue=$(grep -oiE '\b[0-9a-f]{32,128}\b' "${fichier}.${s}" | head -n 1); lue=$(timeout "$delai" "${s}sum" "$fichier" 2>/dev/null | cut -d' ' -f1)
    [[ -n "$lue" ]] || { signaler $UNKNOWN "somme de contrôle non calculée en ${delai} s"; break; }
    if [[ "${attendue,,}" == "$lue" ]]; then somme=", somme ${s} vérifiée"; else signaler $CRITICAL "${nom} : somme ${s} différente"; fi
    break
done
mesure age_archive "$age_h" "h" "" "$seuil_critical"
mesure taille "$((poids / 1048576))" "Mo"
conclure "${nom} relue en entier${nombre:+, ${nombre} fichier(s)}, $(octets "$poids")${somme}"
