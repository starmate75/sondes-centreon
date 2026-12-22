#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_swarm_services.sh
# Description : Compare les répliques voulues et en service des services Docker
#               Swarm, et signale les mises à jour interrompues ou annulées
#               automatiquement
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_swarm_services.sh [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une mise à jour Swarm qui échoue se met en pause et laisse deux versions en
# service ; avec --update-failure-action rollback, elle revient en arrière sans
# prévenir. Dans les deux cas, docker service ls n'affiche rien d'anormal.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - aucune réplique en service → CRITICAL ; une partie seulement → WARNING,
#     avec la dernière erreur de tâche
#   - mise à jour en pause après un échec → CRITICAL ; annulée automatiquement
#     → WARNING
#   - service volontairement réduit à zéro : ignoré ; tâches uniques (job) :
#     jugées sur leur achèvement
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer les outils :
#   ./check_docker_swarm_services.sh -E '^outils_'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_swarm_services]=/usr/lib/nagios/plugins/check_docker_swarm_services.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des services à ignorer
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "E:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Services Swarm"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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

lire_docker gestionnaire info --format '{{.Swarm.ControlAvailable}}'
[[ "$gestionnaire" == "true" ]] || { echo "UNKNOWN - ${prefixe} : cette machine n'est pas gestionnaire d'une grappe Swarm"; exit $UNKNOWN; }
lire_docker services service ls --format '{{json .}}'
[[ -z "$services" ]] && conclure "aucun service"
mapfile -t liste < <(jq -r '.ID' <<< "$services")
lire_docker details service inspect "${liste[@]}"
total=0; incomplets=0
while IFS="$SEP" read -r nom mode en_service voulues maj message; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $maj in
        paused) signaler $CRITICAL "${nom} : mise à jour interrompue sur échec (${message})" ;;
        rollback_completed|rollback_started) signaler $WARNING "${nom} : mise à jour annulée, retour à la version précédente" ;;
        rollback_paused) signaler $CRITICAL "${nom} : retour arrière lui-même en échec" ;;
    esac
    [[ "$mode" == *job* ]] && continue
    (( en_service >= voulues )) && continue
    incomplets=$((incomplets + 1)); gravite=$WARNING
    (( en_service == 0 )) && gravite=$CRITICAL
    erreur=$(timeout "$delai" docker service ps "$nom" --no-trunc --format '{{.Error}}' 2>/dev/null | grep -m1 .)
    signaler $gravite "${nom} : ${en_service} réplique(s) sur ${voulues}${erreur:+ (${erreur:0:100})}"
done < <(jq -rn '[inputs] | (map(select(type == "array")) | first | map({key: .ID, value: .}) | from_entries) as $d
    | map(select(type == "object"))[] | . as $s | ([$d | to_entries[] | select(.key | startswith($s.ID)) | .value] | first) as $i
    | ($s.Replicas | capture("^(?<a>[0-9]+)/(?<b>[0-9]+)")) as $r
    | [$s.Name, $s.Mode, $r.a, $r.b, ($i.UpdateStatus.State // ""), (($i.UpdateStatus.Message // "") | gsub("[\n]"; " ") | .[0:120])] | join("\u001f")' <<< "${services}${details}")
wait $! || lecture_ratee
mesure services "$total"
mesure services_incomplets "$incomplets" "" 1
conclure "${total} service(s), toutes les répliques en service"
