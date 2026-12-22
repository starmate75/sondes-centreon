#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_journaux.sh
# Description : Cherche les messages d'erreur dans les journaux récents des
#               conteneurs Docker en marche, sans agent de collecte
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_journaux.sh [-N <valeur>] [-E <valeur>]
#               [-r <valeur>] [-i <valeur>] [-f <n>] [-w <n>] [-c <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un conteneur peut être en marche et « healthy » alors que l'application écrit
# « no space left on device » à chaque requête. La fenêtre doit valoir au moins
# l'intervalle entre deux contrôles, pour ne rien manquer.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - lignes correspondant à -r sur la fenêtre ≥ -w / -c (défaut 1 / 50), avec
#     la dernière trouvée
#   - conteneur exigé par -N absent ou arrêté → CRITICAL
#   - journaux illisibles (pilote gelf, syslog…) → UNKNOWN
#   - 20 000 lignes lues au plus par conteneur
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une application, avec ses propres messages :
#   ./check_docker_journaux.sh -N boutique -r 'Exception|deadlock' -i 'HealthCheck'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_journaux]=/usr/lib/nagios/plugins/check_docker_journaux.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exiges=""
exclusion=""
motif="(^|[^[:alnum:]])(panic|fatal|critical|emerg|out of memory|no space left on device|segmentation fault)([^[:alnum:]]|$)"
ignorer=""
fenetre=15
seuil_warning=1
seuil_critical=50
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -N  Conteneurs à lire, séparés par des virgules (défaut : tous ceux en
      marche)
  -E  Expression régulière des conteneurs à ignorer
  -r  Expression régulière étendue cherchée, sans tenir compte de la casse
      (défaut : panic, fatal, critical, emerg, out of memory, no space left on
      device, segmentation fault)
  -i  Expression régulière des lignes à ignorer
  -f  Fenêtre de lecture, en minutes (défaut 15)
  -w  Lignes trouvées dans un conteneur avant WARNING (défaut 1)
  -c  Lignes trouvées dans un conteneur avant CRITICAL (défaut 50)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "N:E:r:i:f:w:c:t:h" opt; do
    case $opt in
        N) exiges="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        r) motif="$OPTARG" ;;
        i) ignorer="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Journaux Docker"
etat=$OK
problemes=()
perfdata=""

# Interroge le démon Docker et range la réponse dans la variable nommée $1 ;
# ensuite : arguments de docker. Appelée hors sous-shell pour que ses exit
# terminent la sonde
lire_docker() {
    local contenu_lu retour_lu
    contenu_lu=$(timeout "$delai" docker "${@:2}" 2>&1)
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : démon Docker sans réponse en ${delai} s"; exit $CRITICAL; }
    contenu_lu=$(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-160)
    case $contenu_lu in
        *"permission denied"*) echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN ;;
        *"annot connect"*|*"failed to connect"*) echo "CRITICAL - ${prefixe} : démon Docker arrêté ou injoignable"; exit $CRITICAL ;;
    esac
    echo "UNKNOWN - ${prefixe} : docker $2 a échoué (${contenu_lu})"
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

readonly BUDGET=45
if [[ -n "$exiges" ]]; then
    IFS=',' read -r -a liste <<< "$exiges"
    lire_docker en_marche ps --format '{{.Names}}'
else
    lire_docker en_marche ps --format '{{.Names}}'
    mapfile -t liste <<< "$en_marche"
fi
lus=0; total=0
for nom in "${liste[@]}"; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    grep -qxF -- "$nom" <<< "$en_marche" || { signaler $CRITICAL "${nom} absent ou arrêté"; continue; }
    reste=$((BUDGET - SECONDS))
    (( reste < 2 )) && { signaler $UNKNOWN "${BUDGET} s écoulées, conteneurs lus en partie seulement"; break; }
    (( reste > delai )) && reste=$delai
    journal=$(timeout "$reste" docker logs --since "${fenetre}m" --tail 20000 "$nom" 2>&1)
    retour=$?
    if (( retour != 0 )); then
        # Un conteneur supprimé entre-temps n'est pas une anomalie
        grep -qi 'no such container' <<< "$journal" && continue
        (( retour == 124 )) && journal="lecture inachevée en ${reste} s"
        signaler $UNKNOWN "${nom} : journaux illisibles ($(tail -1 <<< "$journal" | cut -c1-120))"; continue
    fi
    lus=$((lus + 1))
    trouvees=$(grep -aiE -- "$motif" <<< "$journal")
    [[ -n "$ignorer" ]] && trouvees=$(grep -avE -- "$ignorer" <<< "$trouvees")
    [[ -z "$trouvees" ]] && continue
    nombre=$(wc -l <<< "$trouvees"); total=$((total + nombre))
    derniere=$(tail -1 <<< "$trouvees" | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' | tr -d '\000-\037' | cut -c1-120)
    comparer "$nombre" "$seuil_warning" "$seuil_critical" "${nom} : ${nombre} erreur(s) en ${fenetre} min, dernière : ${derniere}"
done
mesure conteneurs_lus "$lus"
mesure erreurs "$total" "" "$seuil_warning" "$seuil_critical"
conclure "${lus} conteneur(s) lu(s) sur ${fenetre} min, ${total} erreur(s)"
