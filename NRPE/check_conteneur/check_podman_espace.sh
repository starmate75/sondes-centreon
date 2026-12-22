#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_podman_espace.sh
# Description : Surveille l'espace occupé par Podman : remplissage du disque
#               qui porte les images, et espace récupérable (images
#               inutilisées, conteneurs arrêtés, volumes orphelins)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_podman_espace.sh [-U <valeur>] [-w <n>] [-c <n>]
#               [-r <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Chaque compte a son propre stockage Podman : root ne voit pas les images des
# conteneurs sans privilège, rangées dans leur répertoire personnel. Prévoir un
# service par compte.
#
# Contrôles :
#   - occupation du système de fichiers qui porte le stockage ≥ -w / -c (défaut
#     80 / 90 %)
#   - espace récupérable par podman system prune ≥ -r Go (défaut 20) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Conteneurs d'un compte de service :
#   ./check_podman_espace.sh -U applis
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_podman_espace]=/usr/lib/nagios/plugins/check_podman_espace.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

utilisateur=""
seuil_warning=80
seuil_critical=90
recuperable=20
delai=40

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  Compte sans privilège dont mesurer le stockage, par sudo (défaut : compte
      courant)
  -w  Occupation du disque avant WARNING, en % (défaut 80)
  -c  Occupation du disque avant CRITICAL, en % (défaut 90)
  -r  Espace récupérable avant WARNING, en Go (défaut 20)
  -t  Délai maximum en secondes (défaut 40)
AIDE
}

while getopts "U:w:c:r:t:h" opt; do
    case $opt in
        U) utilisateur="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        r) recuperable="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical recuperable delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in podman jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Espace Podman"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

commande=(timeout "$delai")
[[ -n "$utilisateur" ]] && commande+=(sudo -n -H -u "$utilisateur")
# Podman refuse de démarrer depuis un répertoire que le compte ne peut pas lire
cd / || exit $UNKNOWN
racine=$("${commande[@]}" podman info --format '{{.Store.GraphRoot}}' 2>&1)
[[ $? -eq 0 && "${racine##*$'\n'}" == /* ]] || { echo "UNKNOWN - ${prefixe} : podman illisible ($(tail -1 <<< "$racine" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
racine=${racine##*$'\n'}
donnees=$("${commande[@]}" podman system df --format json 2>/dev/null)
jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : mesure impossible ou inachevée en ${delai} s"; exit $UNKNOWN; }
occupation=$("${commande[@]}" df -P "$racine" 2>/dev/null | awk 'NR == 2 { sub("%", "", $5); print $5 }')
[[ -z "$occupation" ]] && { echo "UNKNOWN - ${prefixe} : ${racine} illisible"; exit $UNKNOWN; }
IFS="$SEP" read -r taille perdu images conteneurs < <(jq -r '[(map(.RawSize // 0) | add), (map(.RawReclaimable // 0) | add), (map(select(.Type == "Images").Total) | add // 0), (map(select(.Type == "Containers").Total) | add // 0)] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
comparer "$occupation" "$seuil_warning" "$seuil_critical" "disque de ${racine} occupé à ${occupation} %"
comparer "$((perdu / 1073741824))" "$recuperable" "" "$(octets "$perdu") récupérables par podman system prune"
mesure occupation_disque "$occupation" "%" "$seuil_warning" "$seuil_critical"
mesure taille_podman "$((taille / 1048576))" "Mo"
mesure recuperable "$((perdu / 1048576))" "Mo" "$((${recuperable%.*} * 1024))"
conclure "${images} image(s) et ${conteneurs} conteneur(s), $(octets "$taille") dont $(octets "$perdu") récupérables, disque à ${occupation} %"
