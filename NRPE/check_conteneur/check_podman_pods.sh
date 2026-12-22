#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_podman_pods.sh
# Description : Vérifie les pods Podman : pod dégradé dont un conteneur est
#               tombé pendant que les autres tournent, pod arrêté ou figé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_podman_pods.sh [-U <valeur>] [-e <valeur>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un pod regroupe des conteneurs solidaires. Quand un seul tombe, podman ps ne
# montre que les survivants : seul l'état Degraded du pod dit que l'application
# est amputée.
#
# Contrôles :
#   - pod dégradé (Degraded) ou en erreur → CRITICAL, avec les conteneurs
#     tombés
#   - pod arrêté (Exited, Stopped) ou en pause → WARNING, CRITICAL s'il est
#     exigé (-e)
#   - pod exigé absent → CRITICAL
#   - aucun pod → OK
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Pods d'un compte de service :
#   ./check_podman_pods.sh -U applis -e boutique
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_podman_pods]=/usr/lib/nagios/plugins/check_podman_pods.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

utilisateur=""
exiges=""
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  Compte sans privilège à contrôler, par sudo (défaut : compte courant)
  -e  Pods qui doivent être en marche, séparés par des virgules
  -E  Expression régulière des pods à ignorer
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "U:e:E:t:h" opt; do
    case $opt in
        U) utilisateur="$OPTARG" ;;
        e) exiges="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in podman jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Pods Podman"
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

commande=(timeout "$delai")
[[ -n "$utilisateur" ]] && commande+=(sudo -n -H -u "$utilisateur")
cd / || exit $UNKNOWN
sortie=$("${commande[@]}" podman pod ps --format json 2>&1)
donnees=$(sed -n '/^\[/,$p' <<< "$sortie")
jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : liste illisible ($(tail -1 <<< "$sortie" | tr '|' '/' | cut -c1-140))"; exit $UNKNOWN; }
total=0; en_marche=0; presents=" "
while IFS="$SEP" read -r nom statut tombes; do
    [[ -z "$nom" ]] && continue
    presents+="${nom} "
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); gravite=$WARNING
    [[ ",${exiges}," == *",${nom},"* ]] && gravite=$CRITICAL
    case $statut in
        Running) en_marche=$((en_marche + 1)) ;;
        Degraded|Dead|Error) signaler $CRITICAL "pod ${nom} dégradé : ${tombes}" ;;
        Created) [[ $gravite -eq $CRITICAL ]] && signaler $CRITICAL "pod ${nom} jamais démarré" ;;
        *) signaler $gravite "pod ${nom} arrêté (${statut})" ;;
    esac
done < <(jq -r '.[] | [.Name, .Status, ([.Containers[]? | select(.Status != "running") | .Names + " (" + .Status + ")"] | join(", "))] | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
IFS=',' read -r -a liste <<< "$exiges"
for nom in "${liste[@]}"; do
    [[ "$presents" == *" ${nom} "* ]] || signaler $CRITICAL "pod ${nom} absent"
done
mesure pods "$total"
mesure pods_en_marche "$en_marche"
conclure "${total} pod(s), ${en_marche} en marche"
