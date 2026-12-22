#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_services.sh
# Description : Repère les services Kubernetes sans aucun pod prêt derrière eux
#               : sélecteur qui ne correspond à rien, ou pods tous en échec de
#               leur sonde de disponibilité
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_services.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-c <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un service sans destination accepte toujours les connexions dans sa
# définition, mais les refuse toutes en réalité. La cause la plus courante est
# une étiquette de pod renommée sans toucher au sélecteur.
#
# Droits de lecture du compte (RBAC) : services, endpointslices
#
# Contrôles :
#   - service avec sélecteur et aucune destination → WARNING, ou CRITICAL s'il
#     correspond à -c
#   - destinations présentes mais aucune prête → idem
#   - services sans sélecteur ou de type ExternalName : ignorés, leurs
#     destinations sont gérées à la main
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Services vitaux en CRITICAL :
#   ./check_k8s_services.sh -c '^production/(web|api)$'
#
#   Ignorer les services des opérateurs :
#   ./check_k8s_services.sh -E '(webhook|metrics)'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_services]=/usr/lib/nagios/plugins/check_k8s_services.sh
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
critique=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -c  Expression régulière des services dont l'absence de pod prêt est CRITICAL
      (défaut : WARNING pour tous)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:c:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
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
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Services Kubernetes"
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

lire_kube services get services "${portee[@]}" -o json
lire_kube tranches get endpointslices.discovery.k8s.io "${portee[@]}" -o json
total=0; vides=0
while IFS="$SEP" read -r nom destinations pretes; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( pretes > 0 )) && continue
    vides=$((vides + 1)); gravite=$WARNING
    [[ -n "$critique" && "$nom" =~ $critique ]] && gravite=$CRITICAL
    if (( destinations == 0 )); then signaler "$gravite" "${nom} : aucun pod démarré ne correspond au sélecteur"
    else signaler "$gravite" "${nom} : ${destinations} pod(s), aucun prêt"; fi
done < <(jq -rn '
    input as $services | input as $tranches
    | (reduce $tranches.items[] as $t ({}; ($t.metadata.namespace + "/" + ($t.metadata.labels["kubernetes.io/service-name"] // "")) as $cle
        | .[$cle] = [((.[$cle] // [])[]), ($t.endpoints[]? | {cible: (.targetRef.uid // .addresses[0]), pret: (.conditions.ready != false)})])) as $par_service
    | $services.items[] | select(((.spec.selector // {}) | length) > 0 and .spec.type != "ExternalName")
    | (.metadata.namespace + "/" + .metadata.name) as $nom | ($par_service[$nom] // []) as $cibles
    | [$nom, ([$cibles[].cible] | unique | length), ([$cibles[] | select(.pret).cible] | unique | length)] | map(tostring) | join("\u001f")' <<< "${services}${tranches}")
wait $! || lecture_ratee
mesure services "$total"
mesure services_sans_pod "$vides" "" 1
conclure "${total} service(s) à sélecteur, tous avec au moins un pod prêt"
