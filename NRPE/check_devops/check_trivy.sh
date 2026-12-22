#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_trivy.sh
# Description : Compte les vulnérabilités corrigeables des images de
#               conteneurs, analysées par Trivy, et nomme les images les plus
#               touchées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_trivy.sh [-F <valeur>] [-G] [-i <valeur>] [-s <valeur>]
#               [-w <n>] [-c <n>] [-a <n>] [-x <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une image saine le jour de sa construction ne le reste pas : les failles sont
# publiées après. La sonde ne retient que celles qui ont un correctif, donc que
# l'on peut supprimer en reconstruisant ou en mettant à jour l'image.
#
# Analyser une image prend de quelques secondes à plusieurs minutes, trop pour
# Centreon : l'analyse se fait par cron avec -G, sous un compte autorisé à lire
# les images, et la sonde lit le résultat.
#
# Contrôles :
#   - vulnérabilités CRITICAL corrigeables ≥ -c (défaut 1) → CRITICAL
#   - vulnérabilités HIGH corrigeables ≥ -w (défaut 1) → WARNING
#   - image impossible à analyser → WARNING
#   - résultat absent, illisible ou plus vieux que -a heures (défaut 50) →
#     UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Analyse nocturne des conteneurs en marche :
#   ./check_trivy.sh -G
#
#   Analyse de deux images précises :
#   ./check_trivy.sh -G -i nginx:1.27,registry.exemple.fr/boutique:2.4
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_trivy]=/usr/lib/nagios/plugins/check_trivy.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

fichier="/var/tmp/check_trivy.json"
generer=0
images=""
serveur=""
hautes_warning=1
critiques_critical=1
age=50
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -F  Fichier de résultat (défaut /var/tmp/check_trivy.json)
  -G  Analyser les images et ranger le résultat dans -F (à mettre en cron)
  -i  Avec -G : images à analyser, séparées par des virgules (par défaut,
      celles des conteneurs Docker en marche)
  -s  Avec -G : adresse d'un serveur Trivy (exemple : http://192.0.2.20:4954)
  -w  Vulnérabilités de gravité HIGH avant WARNING (défaut 1)
  -c  Vulnérabilités de gravité CRITICAL avant CRITICAL (défaut 1)
  -a  Âge maximal du résultat, en heures (défaut 50)
  -x  Expression régulière des images à ignorer, sur leur nom
AIDE
}

while getopts "F:Gi:s:w:c:a:x:h" opt; do
    case $opt in
        F) fichier="$OPTARG" ;;
        G) generer=1 ;;
        i) images="$OPTARG" ;;
        s) serveur="$OPTARG" ;;
        w) hautes_warning="$OPTARG" ;;
        c) critiques_critical="$OPTARG" ;;
        a) age="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in hautes_warning critiques_critical age; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

prefixe="Trivy"
etat=$OK
problemes=()
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

if [[ "$generer" == "1" ]]; then
    command -v trivy >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : trivy introuvable"; exit $UNKNOWN; }
    if [[ -n "$images" ]]; then
        liste=$(tr ',' '\n' <<< "$images" | sort -u)
    else
        liste=$(docker ps --format '{{.Image}}' 2>&1) || { echo "UNKNOWN - ${prefixe} : liste des conteneurs impossible (${liste:0:120})"; exit $UNKNOWN; }
        liste=$(sort -u <<< "$liste")
    fi
    provisoire=$(mktemp "${fichier}.XXXXXX") || { echo "UNKNOWN - ${prefixe} : écriture impossible à côté de ${fichier}"; exit $UNKNOWN; }
    erreurs=$(mktemp)
    trap 'rm -f "$provisoire" "$erreurs"' EXIT
    arguments=(image --quiet --format json --scanners vuln --severity "HIGH,CRITICAL" --ignore-unfixed)
    [[ -n "$serveur" ]] && arguments+=(--server "$serveur")
    # Cause d'un échec : la dernière ligne non vide, sans l'horodatage ni le niveau
    erreur_trivy() {
        local texte
        texte=$(grep -v '^[[:space:]]*$' "$erreurs" | tail -1 | sed 's/^.*\(FATAL\|ERROR\)[[:space:]]*//; s/[[:cntrl:]]//g' | cut -c1-160)
        echo "${texte:-cause inconnue}"
    }
    analysees=0
    while read -r image; do
        [[ -z "$image" ]] && continue
        analysees=$((analysees + 1))
        # Une même faille touche souvent plusieurs paquets : comptée une fois
        if ! trivy "${arguments[@]}" "$image" 2>"$erreurs" </dev/null | jq -c --arg i "$image" '
            [.Results[]?.Vulnerabilities[]? | {id: .VulnerabilityID, g: .Severity}] | unique
            | {image: $i, critiques: (map(select(.g == "CRITICAL")) | length), hautes: (map(select(.g == "HIGH")) | length), exemples: (sort_by(.g) | map(.id)[:3])}' >> "$provisoire" \
            || (( PIPESTATUS[0] != 0 )); then
            jq -nc --arg i "$image" --arg e "$(erreur_trivy)" '{image: $i, erreur: $e}' >> "$provisoire"
        fi
    done <<< "$liste"
    # Lu ensuite par le compte de supervision
    chmod 644 "$provisoire"
    mv -f "$provisoire" "$fichier"
    echo "OK - ${prefixe} : ${analysees} image(s) analysée(s), résultat dans ${fichier}"
    exit $OK
fi

[[ -r "$fichier" ]] || { echo "UNKNOWN - ${prefixe} : ${fichier} absent ou illisible, l'analyse planifiée (-G) a-t-elle tourné ?"; exit $UNKNOWN; }
age_fichier=$(( $(date +%s) - $(stat -c %Y "$fichier") ))
if (( age_fichier > ${age%.*} * 3600 )); then
    echo "UNKNOWN - ${prefixe} : dernière analyse vieille de $(duree "$age_fichier"), la tâche planifiée ne tourne plus"
    exit $UNKNOWN
fi
resultat=$(jq -c -s --arg x "$exclusion" '[.[] | select($x == "" or (.image | test($x) | not))]' "$fichier" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : ${fichier} illisible (JSON attendu)"; exit $UNKNOWN; }
IFS="$SEP" read -r total critiques hautes < <(jq -r '[length, (map(.critiques // 0) | add // 0), (map(.hautes // 0) | add // 0)] | map(tostring) | join("\u001f")' <<< "$resultat")
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune image dans le résultat"; exit $UNKNOWN; }
pires=$(jq -r '[.[] | select((.critiques // 0) + (.hautes // 0) > 0)] | sort_by(-.critiques, -.hautes)[:4] | map("\(.image) \(.critiques) critique(s) et \(.hautes) haute(s) (\(.exemples | join(" ")))") | join(", ")' <<< "$resultat")
if (( ${critiques_critical%.*} > 0 && critiques >= ${critiques_critical%.*} )); then
    signaler $CRITICAL "${critiques} vulnérabilité(s) critique(s) et ${hautes} haute(s) corrigeables : ${pires}"
elif (( ${hautes_warning%.*} > 0 && hautes >= ${hautes_warning%.*} )); then
    signaler $WARNING "${hautes} vulnérabilité(s) haute(s) corrigeables : ${pires}"
fi
while IFS="$SEP" read -r image erreur; do
    [[ -n "$image" ]] && signaler $WARNING "${image} pas analysée : ${erreur}"
done < <(jq -r '.[] | select(.erreur != null) | [.image, .erreur] | join("\u001f")' <<< "$resultat")
mesure images "$total"
mesure vulnerabilites_critiques "$critiques" "" "" "$critiques_critical"
mesure vulnerabilites_hautes "$hautes" "" "$hautes_warning"
conclure "${total} image(s), ${critiques} vulnérabilité(s) critique(s) et ${hautes} haute(s) corrigeables, analyse vieille de $(duree "$age_fichier")"
