#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_recreation.sh
# Description : Repère les conteneurs Docker qui tournent encore sur une
#               ancienne image alors que la nouvelle est déjà téléchargée :
#               mise à jour faite à moitié
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_recreation.sh [-E <valeur>] [-c <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# docker pull ou docker build ne touche pas aux conteneurs en marche : sans
# docker compose up -d, la faille corrigée dans la nouvelle image reste
# ouverte. La sonde compare l'image exécutée à celle que désigne aujourd'hui
# son étiquette, sans accès à Internet.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - conteneur dont l'étiquette désigne une image locale plus récente →
#     WARNING, CRITICAL s'il correspond à -c
#   - étiquette supprimée de l'hôte : comptée, conteneur impossible à recréer
#     sans téléchargement
#   - image désignée par son empreinte : ignorée, elle ne peut pas changer
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Conteneurs exposés en CRITICAL :
#   ./check_docker_recreation.sh -c '^(web|proxy)'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_recreation]=/usr/lib/nagios/plugins/check_docker_recreation.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
critique=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des conteneurs à ignorer
  -c  Expression régulière des conteneurs à passer en CRITICAL (défaut :
      WARNING pour tous)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "E:c:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        c) critique="$OPTARG" ;;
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

prefixe="Images Docker en service"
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

lire_docker identifiants ps -q --no-trunc
[[ -z "$identifiants" ]] && conclure "aucun conteneur en marche"
mapfile -t liste <<< "$identifiants"
lire_docker conteneurs inspect "${liste[@]}"
total=0; perimes=0; sans_etiquette=0; precedente=""; actuelle=""
while IFS="$SEP" read -r etiquette nom executee; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    if [[ "$etiquette" != "$precedente" ]]; then
        actuelle=$(timeout "$delai" docker image inspect --format '{{.Id}} {{.Created}}' "$etiquette" 2>/dev/null)
        precedente=$etiquette
    fi
    [[ -z "$actuelle" ]] && { sans_etiquette=$((sans_etiquette + 1)); continue; }
    [[ "${actuelle%% *}" == "$executee" ]] && continue
    perimes=$((perimes + 1)); gravite=$WARNING
    [[ -n "$critique" && "$nom" =~ $critique ]] && gravite=$CRITICAL
    signaler $gravite "${nom} à recréer : ${etiquette} a changé (image du $(date -d "${actuelle#* }" +%d/%m/%Y 2>/dev/null))"
done < <(jq -r '.[] | select(.Config.Image | test("@sha256:|^sha256:|^[0-9a-f]{12,64}$") | not) | [.Config.Image, (.Name | ltrimstr("/")), .Image] | join("\u001f")' <<< "$conteneurs" | sort)
wait $! || lecture_ratee
mesure conteneurs "$total"
mesure conteneurs_a_recreer "$perimes" "" 1
mesure etiquettes_absentes "$sans_etiquette"
conclure "${total} conteneur(s) sur l'image que désigne leur étiquette$( (( sans_etiquette > 0 )) && echo ", ${sans_etiquette} dont l'étiquette n'existe plus")"
