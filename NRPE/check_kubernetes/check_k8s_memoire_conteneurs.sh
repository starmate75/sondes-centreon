#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_memoire_conteneurs.sh
# Description : Compare la mémoire utilisée par chaque conteneur Kubernetes à
#               sa limite, pour prévenir avant que le noyau ne le tue
#               (OOMKilled)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_memoire_conteneurs.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-w <n>] [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un conteneur qui atteint sa limite est tué sans préavis. La mesure est celle
# que le kubelet surveille (mémoire active, sans le cache de fichiers
# récupérable) : c'est la bonne à comparer à la limite.
#
# Droits de lecture du compte (RBAC) : pods, pods.metrics.k8s.io
#
# Contrôles :
#   - mémoire d'un conteneur ≥ -w / -c de sa limite (défaut 85 / 95 %)
#   - conteneurs sans limite : ignorés, voir check_k8s_limites.sh
#   - serveur de métriques absent → UNKNOWN ; en panne → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Une machine Java qui réserve sa mémoire d'avance :
#   ./check_k8s_memoire_conteneurs.sh -n production -E 'production/recherche-' -w 90
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_memoire_conteneurs]=/usr/lib/nagios/plugins/check_k8s_memoire_conteneurs.sh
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
seuil_warning=85
seuil_critical=95
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Mémoire d'un conteneur avant WARNING, en % de sa limite (défaut 85)
  -c  Mémoire d'un conteneur avant CRITICAL, en % de sa limite (défaut 95)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:w:c:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Mémoire des conteneurs"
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

# Fonction jq : quantité Kubernetes (250m, 1Gi, 2k) en nombre
readonly QUANTITES='def nombre: tostring | capture("^(?<v>[-+0-9.]+([eE][-+]?[0-9]+)?)(?<u>[a-zA-Z]*)$") | (.v | tonumber) * ({"": 1, "n": 1e-9, "u": 1e-6, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15, "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511627776, "Pi": 1125899906842624}[.u] // 1);'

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

route=/apis/metrics.k8s.io/v1beta1/pods
[[ -n "$espace" ]] && route="/apis/metrics.k8s.io/v1beta1/namespaces/${espace}/pods"
lire_kube pods get pods "${portee[@]}" --field-selector status.phase=Running -o json
lire_kube mesures get --raw "$route"
total=0; maximum=0
while IFS="$SEP" read -r nom part utilise limite; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( part > maximum )) && maximum=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} à ${part} % de sa limite ($(octets "$utilise") sur $(octets "$limite"))"
done < <(jq -rn "$QUANTITES"'
    input as $pods | input as $mesures
    | (reduce ($mesures.items[]? | (.metadata.namespace + "/" + .metadata.name) as $p | .containers[] | {cle: ($p + "(" + .name + ")"), v: (.usage.memory | nombre)}) as $m ({}; .[$m.cle] = $m.v)) as $usage
    | [$pods.items[] | (.metadata.namespace + "/" + .metadata.name) as $p | (.spec.containers + [.spec.initContainers[]? | select(.restartPolicy == "Always")])[] | select(.resources.limits.memory != null)
       | ($p + "(" + .name + ")") as $cle | select($usage[$cle] != null) | (.resources.limits.memory | nombre) as $l | select($l > 0)
       | [$cle, ($usage[$cle] * 100 / $l | floor), $usage[$cle], $l]] | sort_by(-.[1])[] | map(tostring) | join("\u001f")' <<< "${pods}${mesures}")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun conteneur limité en mémoire n'a de mesure"; exit $UNKNOWN; }
mesure conteneurs_limites "$total"
mesure part_maximale "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} conteneur(s) limité(s), le plus proche de sa limite à ${maximum} %"
