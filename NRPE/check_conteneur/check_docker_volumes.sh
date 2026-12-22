#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_volumes.sh
# Description : Mesure la taille des volumes Docker un par un, pour repérer
#               celui qui grossit avant qu'il ne remplisse le disque de l'hôte
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_volumes.sh [-w <n>] [-c <n>] [-E <valeur>]
#               [-s <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un volume nommé n'a pas de quota : une base ou un répertoire de journaux y
# grossit sans limite. L'espace global est suivi par check_docker_espace.sh,
# cette sonde dit quel volume est en cause.
#
# Docker parcourt tous les fichiers pour les mesurer : une exécution par heure
# suffit, plutôt que toutes les cinq minutes.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - taille d'un volume ≥ -w / -c Go (défaut 50 / 100)
#   - volumes qu'aucun conteneur n'utilise : comptés avec leur taille
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une base volumineuse à part :
#   ./check_docker_volumes.sh -E '^photos_' -w 20 -c 40 -t 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_volumes]=/usr/lib/nagios/plugins/check_docker_volumes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=50
seuil_critical=100
exclusion=""
socket="/var/run/docker.sock"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Taille d'un volume avant WARNING, en Go (défaut 50)
  -c  Taille d'un volume avant CRITICAL, en Go (défaut 100)
  -E  Expression régulière des volumes à ignorer
  -s  Socket du démon (défaut /var/run/docker.sock)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "w:c:E:s:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        s) socket="$OPTARG" ;;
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
for outil in docker jq timeout curl; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Volumes Docker"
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

[[ -S "$socket" ]] || { echo "CRITICAL - ${prefixe} : socket ${socket} absente, démon Docker arrêté"; exit $CRITICAL; }
[[ -w "$socket" ]] || { echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN; }
donnees=$(curl -s -S --max-time "$delai" --unix-socket "$socket" 'http://localhost/system/df?type=volume' 2>&1)
case $? in
    0) ;;
    28) echo "UNKNOWN - ${prefixe} : mesure inachevée en ${delai} s, augmenter -t"; exit $UNKNOWN ;;
    *) echo "CRITICAL - ${prefixe} : démon Docker injoignable (${donnees:0:120})"; exit $CRITICAL ;;
esac
total=0; somme=0; orphelins=0; somme_orphelins=0; maximum=0; premier=""
while IFS="$SEP" read -r nom taille utilisateurs; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); somme=$((somme + taille))
    (( taille > maximum )) && { maximum=$taille; premier=$nom; }
    (( utilisateurs == 0 )) && { orphelins=$((orphelins + 1)); somme_orphelins=$((somme_orphelins + taille)); }
    # Un volume anonyme porte 64 caractères : le début suffit à le retrouver
    comparer "$(LC_ALL=C awk -v t="$taille" 'BEGIN { printf "%.2f", t / 1073741824 }')" "$seuil_warning" "$seuil_critical" "volume ${nom:0:40} de $(octets "$taille")"
done < <(jq -r '(.Volumes // .VolumeUsage.Items // [])[] | select((.UsageData.Size // -1) >= 0) | [.Name, .UsageData.Size, .UsageData.RefCount] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
mesure volumes "$total"
mesure taille_totale "$((somme / 1048576))" "Mo"
mesure taille_maximale "$((maximum / 1048576))" "Mo"
mesure volumes_inutilises "$orphelins"
(( total == 0 )) && conclure "aucun volume"
conclure "${total} volume(s), $(octets "$somme"), le plus gros : ${premier:0:40} ($(octets "$maximum")), ${orphelins} inutilisé(s) ($(octets "$somme_orphelins"))"
