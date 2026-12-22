#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_images.sh
# Description : Audite les images des pods Kubernetes : étiquette latest ou
#               absente, registre non autorisé, et répliques d'une même charge
#               qui n'exécutent pas la même image
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_images.sh [-k <valeur>] [-K <valeur>] [-n <valeur>]
#               [-E <valeur>] [-r <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Avec l'étiquette latest, deux répliques d'un même déploiement démarrées à un
# mois d'intervalle peuvent exécuter deux versions différentes. La sonde
# compare les empreintes réellement exécutées pour le détecter.
#
# Droits de lecture du compte (RBAC) : pods
#
# Contrôles :
#   - image sans étiquette ou en :latest, sans empreinte → WARNING
#   - répliques d'une même charge avec la même étiquette mais des empreintes
#     différentes → CRITICAL (architectures de nœud identiques supposées)
#   - image venant d'un registre absent de -r → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Registre interne obligatoire :
#   ./check_k8s_images.sh -r registre.exemple.fr,registry.k8s.io
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_images]=/usr/lib/nagios/plugins/check_k8s_images.sh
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
exclusion="^kube-system/"
registres=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom » (défaut
      ^kube-system/)
  -r  Registres autorisés, séparés par des virgules (défaut : tous)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:r:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        r) registres="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Images des pods"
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

lire_kube pods get pods "${portee[@]}" --field-selector status.phase!=Succeeded,status.phase!=Failed -o json
total=0; ecarts=0
while IFS="$SEP" read -r nom image registre flottante versions; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); avant=${#problemes[@]}
    [[ -n "$registres" && ",${registres// /}," != *",${registre},"* ]] && signaler $CRITICAL "${nom} : ${image} vient d'un registre non autorisé"
    (( versions > 1 )) && signaler $CRITICAL "${nom} : ${versions} versions différentes de ${image} en service"
    [[ "$flottante" == "true" ]] && signaler $WARNING "${nom} : ${image} sans version fixée"
    (( ${#problemes[@]} > avant )) && ecarts=$((ecarts + 1))
done < <(jq -r '
    [.items[] | (.metadata.namespace + "/" + ((.metadata.ownerReferences // [])[0].name // .metadata.name)) as $nom
     | ([.status.containerStatuses[]? | {key: .name, value: (.imageID // "" | sub("^.*@"; ""))}] | from_entries) as $empreintes
     | .spec.containers[] | {nom: $nom, conteneur: .name, image: .image, empreinte: ($empreintes[.name] // "")}]
    | group_by([.nom, .conteneur, .image])[] | .[0].image as $image
    | ($image | split("/")) as $morceaux
    | [.[0].nom, $image,
       (if ($morceaux | length) > 1 and ($morceaux[0] | test("[.:]|^localhost$")) then $morceaux[0] else "docker.io" end),
       (($image | contains("@")) | not) and (($morceaux[-1] | contains(":") | not) or ($image | endswith(":latest"))),
       ([.[].empreinte | select(. != "")] | unique | length)] | map(tostring) | join("\u001f")' <<< "$pods")
wait $! || lecture_ratee
mesure images "$total"
mesure images_en_ecart "$ecarts" "" 1
conclure "${total} image(s) en service, toutes à version fixée"
