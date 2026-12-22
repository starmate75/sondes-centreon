#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_instantanes.sh
# Description : Surveille les instantanés de volumes Kubernetes
#               (VolumeSnapshot) : instantanés en erreur ou jamais prêts, et
#               ancienneté du dernier par volume
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_instantanes.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-a <n>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un instantané programmé par un CronJob ou un opérateur est créé dans tous les
# cas : c'est son champ readyToUse qui dit s'il pourra servir à restaurer.
#
# Droits de lecture du compte (RBAC) : volumesnapshots.snapshot.storage.k8s.io
#
# Contrôles :
#   - instantané le plus récent d'un volume en erreur → CRITICAL ; un plus
#     ancien en erreur → WARNING
#   - instantané pas encore prêt au bout de -m minutes (défaut 60) → WARNING
#   - dernier instantané utilisable plus vieux que -a heures (facultatif) →
#     CRITICAL
#   - aucun instantané → UNKNOWN si -a est demandé, OK sinon
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un instantané par nuit exigé :
#   ./check_k8s_instantanes.sh -n production -a 26
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_instantanes]=/usr/lib/nagios/plugins/check_k8s_instantanes.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

kubeconfig=""
contexte=""
espace=""
exclusion=""
age_max=""
minutes=60
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -a  Âge maximal du dernier instantané utilisable de chaque volume, en heures
      (facultatif)
  -m  Durée de préparation d'un instantané avant WARNING, en minutes (défaut
      60)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:a:m:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        a) age_max="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_max minutes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Instantanés de volumes"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$espace" ]] && portee=(-n "$espace")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_kube"' EXIT
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Fonction jq : âge d'une date Kubernetes, en secondes. jq 1.6 se décale d'une
# heure en été si le fuseau n'est pas UTC
export TZ=UTC
readonly DATES='def age: if . == null then 0 else (now - (sub("[.][0-9]+"; "") | fromdateiso8601)) | floor end;'

# Lit le cluster dans la variable nommée $1 ; ensuite : arguments de kubectl.
# Appelée hors sous-shell pour que ses exit terminent la sonde. Avec
# facultatif=1, un type d'objet absent du cluster rend 1 au lieu de conclure
lire_kube() {
    local contenu_lu erreur_lue motif_lu retour_lu reste_lu=$((BUDGET - SECONDS))
    (( reste_lu < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_lu > delai )) && reste_lu=$delai
    contenu_lu=$(timeout "$reste_lu" kubectl "${options_kube[@]}" "${@:2}" 2>"$journal_kube")
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : API du cluster sans réponse en ${reste_lu} s"; exit $CRITICAL; }
    erreur_lue=$(grep -vE '^(Warning|[EWI][0-9]{4}) ?' "$journal_kube" | tail -1)
    erreur_lue=${erreur_lue:-$(tail -1 "$journal_kube")}
    motif_lu=$erreur_lue
    erreur_lue=$(sed 's/^Error from server ([A-Za-z]*): //' <<< "$erreur_lue" | tr '|' '/' | cut -c1-160)
    case $motif_lu in
        *"have a resource type"*|*"could not find the requested resource"*|*"(NotFound)"*|*"not found"*)
            [[ "${facultatif:-0}" == "1" ]] && return 1
            echo "UNKNOWN - ${prefixe} : absent de ce cluster (${erreur_lue})"; exit $UNKNOWN ;;
        *orbidden*|*nauthorized*|*"must be logged in"*|*"provide credentials"*)
            echo "UNKNOWN - ${prefixe} : droits insuffisants (${erreur_lue})"; exit $UNKNOWN ;;
        *localhost:8080*|*"no such file"*|*"does not exist"*|*"permission denied"*|*"error loading config"*)
            echo "UNKNOWN - ${prefixe} : kubeconfig absent ou illisible par $(id -un) (${erreur_lue})"; exit $UNKNOWN ;;
        *"unable to handle the request"*)
            echo "CRITICAL - ${prefixe} : le service qui fournit ces données au cluster est arrêté (${erreur_lue})"; exit $CRITICAL ;;
        *"unknown flag"*|*"invalid argument"*)
            echo "UNKNOWN - ${prefixe} : ${erreur_lue}"; exit $UNKNOWN ;;
    esac
    echo "CRITICAL - ${prefixe} : cluster injoignable (${erreur_lue})"
    exit $CRITICAL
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

lire_kube donnees get volumesnapshots.snapshot.storage.k8s.io "${portee[@]}" -o json
total=0; en_erreur=0; volumes=0
while IFS="$SEP" read -r genre nom detail secondes; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    case $genre in
        instantane) total=$((total + 1)) ;;
        erreur_recente) en_erreur=$((en_erreur + 1)); signaler $CRITICAL "${nom} : dernier instantané en erreur (${detail})" ;;
        erreur) en_erreur=$((en_erreur + 1)); signaler $WARNING "${nom} : instantané en erreur (${detail})" ;;
        attente) (( secondes >= minutes * 60 )) && signaler $WARNING "${nom} : instantané ${detail} pas prêt depuis $(duree "$secondes")" ;;
        volume)
            volumes=$((volumes + 1))
            [[ -z "$age_max" ]] && continue
            if [[ "$secondes" == "-1" ]]; then signaler $CRITICAL "${nom} : aucun instantané utilisable"
            else comparer "$((secondes / 3600))" "" "$age_max" "${nom} : dernier instantané utilisable vieux de $(duree "$secondes")"; fi ;;
    esac
done < <(jq -r "$DATES"'
    [.items[] | {volume: (.metadata.namespace + "/" + (.spec.source.persistentVolumeClaimName // .metadata.name)), nom: .metadata.name, date: (.status.creationTime // .metadata.creationTimestamp),
       pret: (.status.readyToUse == true), erreur: (.status.error.message // "" | gsub("\n"; " ") | .[0:120])}]
    | group_by(.volume)[] | sort_by(.date) | . as $tous | .[0].volume as $volume
    | (.[] | ["instantane", $volume, .nom, 0]),
      (.[] | select(.erreur != "" and (.pret | not)) | [(if .nom == $tous[-1].nom then "erreur_recente" else "erreur" end), $volume, .erreur, 0]),
      (.[] | select(.erreur == "" and (.pret | not)) | ["attente", $volume, .nom, (.date | age)]),
      ["volume", $volume, "", ([.[] | select(.pret)] | if length > 0 then (last.date | age) else -1 end)]
    | map(tostring) | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
(( total == 0 )) && [[ -n "$age_max" ]] && { echo "UNKNOWN - ${prefixe} : aucun instantané trouvé"; exit $UNKNOWN; }
mesure instantanes "$total"
mesure volumes_couverts "$volumes"
mesure instantanes_en_erreur "$en_erreur" "" 1 1
conclure "${total} instantané(s) pour ${volumes} volume(s), aucun en erreur"
