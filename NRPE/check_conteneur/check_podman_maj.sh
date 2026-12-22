#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_podman_maj.sh
# Description : Signale les conteneurs Podman en mise à jour automatique dont
#               une nouvelle image attend au registre, ou dont le registre ne
#               répond plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_podman_maj.sh [-U <valeur>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# podman auto-update ne met à jour que les conteneurs étiquetés
# io.containers.autoupdate et lancés par systemd. Si sa minuterie n'est pas
# activée, ou si l'image neuve ne démarre pas, l'ancienne reste en service sans
# un mot.
#
# Le registre est interrogé à chaque passage : un contrôle par jour suffit.
#
# Contrôles :
#   - mise à jour en attente → WARNING ; -c ou plus (facultatif) → CRITICAL
#   - registre injoignable ou image refusée → UNKNOWN, avec l'erreur
#   - minuterie podman-auto-update.timer inactive : signalée dans la sortie
#   - aucun conteneur étiqueté → OK
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Conteneurs d'un compte de service :
#   ./check_podman_maj.sh -U applis
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_podman_maj]=/usr/lib/nagios/plugins/check_podman_maj.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

utilisateur=""
critical=""
delai=45

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  Compte sans privilège à contrôler, par sudo (défaut : compte courant)
  -c  Mises à jour en attente avant CRITICAL (facultatif ; WARNING dès la
      première)
  -t  Délai maximum en secondes (défaut 45)
AIDE
}

while getopts "U:c:t:h" opt; do
    case $opt in
        U) utilisateur="$OPTARG" ;;
        c) critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in podman jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Mises à jour Podman"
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
journal=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal"' EXIT
donnees=$("${commande[@]}" podman auto-update --dry-run --format json 2>"$journal")
retour=$?
(( retour == 124 )) && { echo "UNKNOWN - ${prefixe} : registre trop lent, vérification inachevée en ${delai} s"; exit $UNKNOWN; }
[[ -z "$donnees" ]] && donnees="[]"
jq -e 'type == "array"' <<< "$donnees" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : réponse illisible"; exit $UNKNOWN; }
(( retour != 0 )) && signaler $UNKNOWN "vérification en échec : $(grep -v '^$' "$journal" | tail -1 | tr '|' '/' | cut -c1-200)"
total=0; attente=0; en_attente=""
while IFS="$SEP" read -r nom image statut; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    case $statut in
        pending) attente=$((attente + 1)); en_attente+="${en_attente:+, }${nom} (${image})" ;;
        failed) signaler $UNKNOWN "${nom} : vérification impossible" ;;
    esac
done < <(jq -r '.[] | [(.ContainerName // .Container // .Unit), .Image, .Updated] | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
comparer "$attente" 1 "$critical" "${attente} mise(s) à jour en attente : ${en_attente}"
minuterie=""
if [[ -z "$utilisateur" ]] && (( total > 0 )) && command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet podman-auto-update.timer || minuterie=", minuterie podman-auto-update inactive"
fi
mesure conteneurs_suivis "$total"
mesure mises_a_jour "$attente" "" 1 "$critical"
(( total == 0 )) && conclure "aucun conteneur en mise à jour automatique"
conclure "${total} conteneur(s) à jour${minuterie}"
