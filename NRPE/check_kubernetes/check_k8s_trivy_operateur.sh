#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_trivy_operateur.sh
# Description : Exploite les rapports de Trivy Operator dans un cluster
#               Kubernetes : failles critiques corrigeables des images en
#               service et secrets oubliés dans une image
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_trivy_operateur.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-w <n>] [-c <n>] [-H] [-T]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Trivy Operator analyse en continu les images réellement exécutées. Une faille
# sans correctif ne se traite pas : elle n'est comptée qu'avec -T. Une même
# image utilisée par dix charges ne compte qu'une fois.
#
# Droits de lecture du compte (RBAC) : vulnerabilityreports et
# exposedsecretreports (aquasecurity.github.io)
#
# Contrôles :
#   - failles critiques corrigeables ≥ -w / -c (défaut 1 / aucun), avec les
#     images les plus touchées
#   - secret critique trouvé dans une image → CRITICAL
#   - aucun rapport → UNKNOWN : l'opérateur n'analyse rien
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Production, failles hautes comprises :
#   ./check_k8s_trivy_operateur.sh -n production -H -w 10 -c 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_trivy_operateur]=/usr/lib/nagios/plugins/check_k8s_trivy_operateur.sh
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
seuil_warning=1
seuil_critical=""
hautes=0
toutes=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Failles critiques corrigeables avant WARNING (défaut 1)
  -c  Failles critiques corrigeables avant CRITICAL (facultatif)
  -H  Compter aussi les failles de gravité HIGH
  -T  Compter aussi les failles sans correctif publié
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:w:c:HTt:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        H) hautes=1 ;;
        T) toutes=1 ;;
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

prefixe="Trivy Operator"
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

lire_kube rapports get vulnerabilityreports.aquasecurity.github.io "${portee[@]}" -o json
lire_kube fuites get exposedsecretreports.aquasecurity.github.io "${portee[@]}" -o json
IFS="$SEP" read -r images failles touchees premieres < <(jq -r --arg exclusion "$exclusion" --argjson hautes "$hautes" --argjson toutes "$toutes" '
    [.items[] | select($exclusion == "" or ((.metadata.namespace + "/" + (.metadata.labels["trivy-operator.resource.name"] // .metadata.name)) | test($exclusion) | not))
     | {image: (.report.artifact.repository + ":" + (.report.artifact.tag // (.report.artifact.digest // "")[0:19])),
        n: ([.report.vulnerabilities[]? | select((.severity == "CRITICAL" or ($hautes == 1 and .severity == "HIGH")) and ($toutes == 1 or (.fixedVersion // "") != "")) | .vulnerabilityID + .resource] | unique | length)}]
    | unique_by(.image) | [length, (map(.n) | add // 0), (map(select(.n > 0)) | length), (map(select(.n > 0)) | sort_by(-.n) | .[0:4] | map("\(.image) (\(.n))") | join(", "))] | map(tostring) | join("\u001f")' <<< "$rapports")
wait $! || lecture_ratee
(( images == 0 )) && { echo "UNKNOWN - ${prefixe} : aucun rapport d'analyse"; exit $UNKNOWN; }
comparer "$failles" "$seuil_warning" "$seuil_critical" "${failles} faille(s) $( (( hautes == 1 )) && echo "critiques ou hautes" || echo "critique(s)") dans ${touchees} image(s) : ${premieres}"
secrets=0
while IFS="$SEP" read -r image nombre; do
    [[ -z "$image" ]] && continue
    secrets=$((secrets + nombre)); signaler $CRITICAL "${nombre} secret(s) critique(s) dans l'image ${image}"
done < <(jq -r --arg exclusion "$exclusion" '[.items[] | select($exclusion == "" or ((.metadata.namespace + "/" + (.metadata.labels["trivy-operator.resource.name"] // .metadata.name)) | test($exclusion) | not)) | select((.report.summary.criticalCount // 0) > 0)
    | {image: (.report.artifact.repository + ":" + (.report.artifact.tag // "")), n: .report.summary.criticalCount}] | unique_by(.image)[] | [.image, (.n | tostring)] | join("\u001f")' <<< "$fuites")
wait $! || lecture_ratee
mesure images_analysees "$images"
mesure failles "$failles" "" "$seuil_warning" "$seuil_critical"
mesure images_touchees "$touchees"
mesure secrets_exposes "$secrets" "" "" 1
conclure "${images} image(s) analysée(s), ${failles} faille(s) retenue(s), aucun secret exposé"
