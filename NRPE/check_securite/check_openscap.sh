#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_openscap.sh
# Description : Lit le dernier résultat d'un contrôle OpenSCAP (CIS, ANSSI,
#               STIG, PCI-DSS) : note, règles graves non respectées et âge du
#               contrôle
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_openscap.sh [-r <valeur>] [-w <n>] [-c <n>] [-g <n>]
#               [-j <n>] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le contrôle lui-même dure plusieurs minutes et se planifie à part : oscap
# xccdf eval --profile anssi_bp28_minimal --results resultat.xml. La sonde en
# tire ce qu'un auditeur demandera : la note, et surtout la liste des règles
# graves encore ouvertes.
#
# Contrôles :
#   - note ≤ -w / -c (défaut 90 / 70)
#   - règles de gravité haute non respectées ≥ -g (défaut 1) → CRITICAL, avec
#     leur nom
#   - contrôle plus vieux que -j jours (défaut 35) ou absent → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Dernier contrôle d'un répertoire :
#   ./check_openscap.sh -r '/var/lib/openscap/resultat-*.xml'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_openscap]=/usr/lib/nagios/plugins/check_openscap.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

resultat=""
seuil_warning=90
seuil_critical=70
graves=1
jours=35
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Fichier XCCDF ou ARF produit par oscap --results (obligatoire ; motif
      accepté : le plus récent est lu)
  -w  Note avant WARNING, sur 100 (défaut 90)
  -c  Note avant CRITICAL, sur 100 (défaut 70)
  -g  Règles graves non respectées avant CRITICAL (défaut 1)
  -j  Âge maximum du contrôle, en jours (défaut 35)
  -E  Expression régulière des règles à ignorer
AIDE
}

while getopts "r:w:c:g:j:E:h" opt; do
    case $opt in
        r) resultat="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        g) graves="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical graves jours; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v xmllint >/dev/null 2>&1 || { echo "UNKNOWN - xmllint introuvable"; exit $UNKNOWN; }

prefixe="Conformité OpenSCAP"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

[[ -n "$resultat" ]] || { echo "UNKNOWN - ${prefixe} : préciser le fichier avec -r"; exit $UNKNOWN; }
fichier=$(compgen -G "$resultat" | xargs -r -d '\n' ls -t 2>/dev/null | head -n 1)
[[ -n "$fichier" ]] || { signaler $CRITICAL "aucun résultat (${resultat})"; conclure ""; }
[[ -r "$fichier" ]] || { echo "UNKNOWN - ${prefixe} : ${fichier} illisible par $(id -un)"; exit $UNKNOWN; }
age=$(( ($(date +%s) - $(stat -c %Y "$fichier")) / 86400 ))
comparer "$age" "" "$jours" "dernier contrôle il y a ${age} j"
# Une ligne par règle : « résultat gravité identifiant » ; les espaces de noms sont ignorés
note=$(xmllint --huge --xpath 'string(//*[local-name()="TestResult"]/*[local-name()="score"])' "$fichier" 2>/dev/null)
[[ "$note" =~ ^[0-9]+(\.[0-9]+)?([eE]\+?[0-9]+)?$ ]] || { echo "UNKNOWN - ${prefixe} : aucune note dans ${fichier}"; exit $UNKNOWN; }
note=$(LC_ALL=C awk -v n="$note" 'BEGIN { printf "%.1f", n }')
regles=$(xmllint --huge --xpath '//*[local-name()="TestResult"]/*[local-name()="rule-result"]' "$fichier" 2>/dev/null | tr '\n' ' ' | sed 's#</[a-z0-9:]*rule-result>#\n#g' | awk '{ i = s = r = ""; if (match($0, /idref="[^"]*"/)) i = substr($0, RSTART + 7, RLENGTH - 8); if (match($0, /severity="[^"]*"/)) s = substr($0, RSTART + 10, RLENGTH - 11); if (match($0, /<[a-z0-9:]*result>[^<]*/)) { r = substr($0, RSTART, RLENGTH); sub(/.*>/, "", r) } sub(/.*_rule_/, "", i); if (i) print r, (s ? s : "unknown"), i }')
[[ -n "$exclusion" ]] && regles=$(awk -v e="$exclusion" '$3 !~ e' <<< "$regles")
juges=$(grep -cE '^(pass|fail|fixed|error) ' <<< "$regles"); echecs=$(grep -c '^fail ' <<< "$regles"); hautes=$(awk '$1 == "fail" && $2 == "high" { print $3 }' <<< "$regles"); nh=$(grep -c . <<< "$hautes")
(( juges > 0 )) || { echo "UNKNOWN - ${prefixe} : aucune règle évaluée"; exit $UNKNOWN; }
(( nh >= ${graves%.*} )) && signaler $CRITICAL "${nh} règle(s) grave(s) non respectée(s) : $(head -n 3 <<< "$hautes" | paste -sd, | sed 's/,/, /g')"
if LC_ALL=C awk -v n="$note" -v s="$seuil_critical" 'BEGIN { exit !(n <= s) }'; then signaler $CRITICAL "note de ${note} sur 100"
elif LC_ALL=C awk -v n="$note" -v s="$seuil_warning" 'BEGIN { exit !(n <= s) }'; then signaler $WARNING "note de ${note} sur 100"; fi
profil=$(xmllint --huge --xpath 'string(//*[local-name()="TestResult"]/*[local-name()="profile"]/@idref)' "$fichier" 2>/dev/null | sed 's/.*_profile_//')
mesure note "$note" "" "${seuil_warning}:" "${seuil_critical}:"
mesure regles_non_respectees "$echecs"
mesure regles_graves "$nh" "" "" "$graves"
mesure age_controle "$age" "j" "" "$jours"
conclure "note de ${note} sur 100${profil:+ (profil ${profil})}, ${echecs} règle(s) non respectée(s) sur ${juges}, aucune grave"
