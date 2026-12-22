#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_politiques_reseau.sh
# Description : Recense les espaces de noms Kubernetes où des pods tournent
#               sans aucune politique réseau : tout le cluster peut leur parler
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_politiques_reseau.sh [-k <valeur>] [-K <valeur>]
#               [-E <valeur>] [-w <n>] [-c <n>] [-i] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Sans NetworkPolicy, un pod compromis joint directement la base de données de
# l'application voisine. Les politiques propres à Cilium et Calico sont
# comptées si leur type existe dans le cluster.
#
# Droits de lecture du compte (RBAC) : namespaces, pods, networkpolicies ;
# ciliumnetworkpolicies et networkpolicies.crd.projectcalico.org si présentes
#
# Contrôles :
#   - espaces de noms avec pods et sans politique ≥ -w / -c (défaut 1 / aucun)
#   - avec -i, seule compte une politique entrante qui vise tous les pods
#     (podSelector vide)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Exiger un filtrage entrant par défaut :
#   ./check_k8s_politiques_reseau.sh -i -E '^(kube-|supervision$)'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_politiques_reseau]=/usr/lib/nagios/plugins/check_k8s_politiques_reseau.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

kubeconfig=""
contexte=""
exclusion="^kube-"
seuil_warning=1
seuil_critical=""
entrant=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom » (défaut ^kube-)
  -w  Espaces de noms sans politique avant WARNING (défaut 1)
  -c  Espaces de noms sans politique avant CRITICAL (facultatif)
  -i  Exiger une politique qui filtre le trafic entrant de tous les pods de
      l'espace
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:w:c:it:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        i) entrant=1 ;;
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

prefixe="Politiques réseau"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_kube"' EXIT
etat=$OK
problemes=()
perfdata=""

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

lire_kube politiques get networkpolicies.networking.k8s.io -A -o json
lire_kube pods get pods -A --field-selector status.phase=Running --no-headers -o custom-columns=E:.metadata.namespace,H:.spec.hostNetwork
if (( entrant == 1 )); then
    proteges=$(jq -r '.items[] | select(((.spec.podSelector.matchLabels // {}) + (.spec.podSelector.matchExpressions // [] | if length > 0 then {a: 1} else {} end) | length) == 0 and ((.spec.policyTypes // ["Ingress"]) | index("Ingress"))) | .metadata.namespace' <<< "$politiques")
else
    proteges=$(jq -r '.items[].metadata.namespace' <<< "$politiques")
    for type in ciliumnetworkpolicies.cilium.io networkpolicies.crd.projectcalico.org; do
        facultatif=1 lire_kube autres get "$type" -A --no-headers -o custom-columns=E:.metadata.namespace && proteges+=$'\n'"$autres"
    done
fi
total=0; nus=()
while read -r nom; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    grep -qxF "$nom" <<< "$proteges" || nus+=("$nom")
done < <(awk '$2 != "true" { print $1 }' <<< "$pods" | sort -u)
liste="${nus[*]:0:10}"
comparer "${#nus[@]}" "$seuil_warning" "$seuil_critical" "${#nus[@]} espace(s) de noms sur ${total} sans politique réseau : ${liste// /, }"
mesure espaces_occupes "$total"
mesure espaces_sans_politique "${#nus[@]}" "" "$seuil_warning" "$seuil_critical"
conclure "${total} espace(s) de noms occupé(s), $((total - ${#nus[@]})) protégé(s)"
