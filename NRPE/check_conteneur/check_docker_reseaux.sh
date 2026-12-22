#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_reseaux.sh
# Description : Surveille les réseaux Docker : adresses bientôt épuisées dans
#               un réseau, et plages par défaut consommées au point de ne plus
#               pouvoir en créer
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_reseaux.sh [-w <n>] [-c <n>] [-E <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans configuration, Docker ne sait créer qu'une trentaine de réseaux. Chaque
# projet Compose en prend un : un jour, docker compose up échoue avec « all
# predefined address pools have been fully subnetted », et aucun conteneur
# n'est en cause.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - adresses attribuées dans un réseau ≥ -w / -c (défaut 80 / 95 %)
#   - sous-réseaux pris dans les plages par défaut ≥ -w / -c, plages lues dans
#     la configuration du démon (default-address-pools)
#   - réseaux sans conteneur en marche : comptés, à supprimer par docker
#     network prune
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer un réseau volontairement petit :
#   ./check_docker_reseaux.sh -E '^vpn$'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_reseaux]=/usr/lib/nagios/plugins/check_docker_reseaux.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=80
seuil_critical=95
exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Occupation avant WARNING, en % (défaut 80)
  -c  Occupation avant CRITICAL, en % (défaut 95)
  -E  Expression régulière des réseaux à ignorer
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "w:c:E:t:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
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
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Réseaux Docker"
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

lire_docker identifiants network ls -q --no-trunc
[[ -z "$identifiants" ]] && { echo "UNKNOWN - ${prefixe} : aucun réseau"; exit $UNKNOWN; }
mapfile -t liste <<< "$identifiants"
lire_docker reseaux network inspect "${liste[@]}"
lire_docker plages info --format '{{json .DefaultAddressPools}}'
# Plages intégrées au démon quand rien n'est configuré
jq -e 'type == "array" and length > 0' <<< "$plages" >/dev/null 2>&1 || plages=$(tr ' ' '\n' <<< "172.17/16:16 172.18/16:16 172.19/16:16 172.20/14:16 172.24/14:16 172.28/14:16 192.168/16:20" | jq -Rc 'split("/") as [$reseau, $reste] | ($reste | split(":")) as [$masque, $taille] | {Base: ($reseau + ".0.0/" + $masque), Size: ($taille | tonumber)}' | jq -sc .)
total=0; inutilises=0; pris=0; possibles=0; maximum=0
while IFS="$SEP" read -r genre nom utilisees capacite conteneurs; do
    if [[ "$genre" == "plages" ]]; then pris=$utilisees; possibles=$capacite; continue; fi
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( conteneurs == 0 )) && [[ "$nom" != "bridge" ]] && inutilises=$((inutilises + 1))
    (( capacite > 0 )) || continue
    part=$((utilisees * 100 / capacite))
    (( part > maximum )) && maximum=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "réseau ${nom} : ${utilisees} adresse(s) prise(s) sur ${capacite}"
done < <(jq -rn '
    def entier: split(".") | map(tonumber) | .[0] * 16777216 + .[1] * 65536 + .[2] * 256 + .[3];
    def taille(p): pow(2; 32 - p) | round;
    input as $reseaux | input as $plages
    | ([$reseaux[] | select(.Driver != "host" and .Driver != "null") | .Name as $nom | (.Containers // {} | length) as $n
        | [.IPAM.Config[]?.Subnet | select(contains(":") | not) | split("/") | {ip: (.[0] | entier), p: (.[1] | tonumber)}] | select(length > 0) | {nom: $nom, n: $n, plages: .}]) as $r
    | ($r[] | (reduce .plages[] as $p (0; . + ([taille($p.p) - 3, 1] | max))) as $c | ["reseau", .nom, .n, $c, .n]),
      ([$plages[] | (.Base | split("/")) as $b | {debut: ($b[0] | entier), taille: taille($b[1] | tonumber), n: (pow(2; .Size - ($b[1] | tonumber)) | round)}] as $q
        | ["plages", "", ([$r[].plages[] | .ip as $ip | select(any($q[]; $ip >= .debut and $ip < .debut + .taille))] | length), ($q | map(.n) | add), 0])
    | map(tostring) | join("\u001f")' <<< "${reseaux}${plages}")
wait $! || lecture_ratee
part=0
(( possibles > 0 )) && part=$((pris * 100 / possibles))
comparer "$part" "$seuil_warning" "$seuil_critical" "plages par défaut : ${pris} réseau(x) sur ${possibles} possibles, dont ${inutilises} sans conteneur"
mesure reseaux "$total"
mesure reseaux_inutilises "$inutilises"
mesure plages_consommees "$part" "%" "$seuil_warning" "$seuil_critical"
mesure occupation_maximale "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} réseau(x) dont ${inutilises} sans conteneur, plages par défaut consommées à ${part} %"
