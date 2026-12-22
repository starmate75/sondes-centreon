#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_kyverno.sh
# Description : Surveille les règles Kyverno d'un cluster Kubernetes :
#               politiques inactives, et objets en infraction relevés par les
#               rapports
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_kyverno.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-w <n>] [-c <n>] [-s] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une politique en mode Audit n'empêche rien : elle ne fait que noter ses
# infractions dans des rapports (PolicyReport) que personne ne lit. La sonde
# les additionne et nomme les politiques les plus enfreintes.
#
# Droits de lecture du compte (RBAC) : politiques de kyverno.io et
# policies.kyverno.io, policyreports et clusterpolicyreports (wgpolicyk8s.io)
#
# Contrôles :
#   - politique pas prête → CRITICAL : ses contrôles ne sont pas appliqués
#   - infractions (fail) ≥ -w / -c (défaut 1 / aucun)
#   - avec -s, infraction de gravité high ou critical → CRITICAL
#   - règle en erreur d'évaluation → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tolérer l'existant, alerter sur le grave :
#   ./check_k8s_kyverno.sh -w 200 -s
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_kyverno]=/usr/lib/nagios/plugins/check_k8s_kyverno.sh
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
graves=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Infractions avant WARNING (défaut 1)
  -c  Infractions avant CRITICAL (facultatif)
  -s  Passer en CRITICAL dès une infraction de gravité high ou critical
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:w:c:st:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) graves=1 ;;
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

prefixe="Kyverno"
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

# Fonctions jq : nom complet d'un objet, une de ses conditions, message raccourci
readonly CONDITIONS='def nom: (if .metadata.namespace then .metadata.namespace + "/" else "" end) + .metadata.name; def cond(t): ([.status.conditions[]? | select(.type == t)] | first) // {status: "", reason: "", message: ""}; def court: (. // "") | tostring | gsub("[\n\t ]+"; " ") | .[0:140];'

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

politiques=""; types=0
# Types d'origine (kyverno.io) puis types CEL, seuls exécutés depuis la version 1.20
for type in clusterpolicies.kyverno.io policies.kyverno.io {,namespaced}{validating,mutating,generating,imagevalidating,deleting}policies.policies.kyverno.io; do
    facultatif=1 lire_kube lot get "$type" "${portee[@]}" -o json && { types=$((types + 1)); politiques+="$lot"; }
done
(( types == 0 )) && { echo "UNKNOWN - ${prefixe} : Kyverno absent de ce cluster"; exit $UNKNOWN; }
lire_kube rapports get policyreports.wgpolicyk8s.io,clusterpolicyreports.wgpolicyk8s.io "${portee[@]}" -o json
total=0
while IFS="$SEP" read -r nom pret texte; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    [[ "$pret" == "True" ]] || signaler $CRITICAL "politique ${nom} inactive${texte:+ : ${texte}}"
done < <(jq -r "$CONDITIONS"'.items[] | cond("Ready") as $c
    | [nom, (if $c.status != "" then $c.status elif .status.ready == true or .status.conditionStatus.ready == true or (.kind | endswith("DeletingPolicy")) then "True" else "" end),
       ((if $c.message then $c.message else ([.status.conditionStatus.conditions[]? | select(.status != "True").message] | first) end) | court)] | join("\u001f")' <<< "$politiques")
wait $! || lecture_ratee
IFS="$SEP" read -r infractions erreurs serieuses premieres < <(jq -r --arg exclusion "$exclusion" "$CONDITIONS"'
    [.items[] | ((.metadata.namespace // "") + "/" + (.scope.name // "")) as $objet | select($exclusion == "" or ($objet | test($exclusion) | not)) | .results[]? | select((.source // "kyverno") | ascii_downcase | startswith("kyverno"))]
    | (map(select(.result == "fail"))) as $f
    | [($f | length), (map(select(.result == "error")) | length), ($f | map(select(.severity == "high" or .severity == "critical")) | length),
       ($f | group_by(.policy) | sort_by(-length) | .[0:4] | map("\(.[0].policy) (\(length))") | join(", "))] | map(tostring) | join("\u001f")' <<< "$rapports")
wait $! || lecture_ratee
if (( graves == 1 && serieuses > 0 )); then signaler $CRITICAL "${serieuses} infraction(s) grave(s) : ${premieres}"
else comparer "$infractions" "$seuil_warning" "$seuil_critical" "${infractions} infraction(s) : ${premieres}"; fi
(( erreurs > 0 )) && signaler $WARNING "${erreurs} règle(s) en erreur d'évaluation"
mesure politiques "$total"
mesure infractions "$infractions" "" "$seuil_warning" "$seuil_critical"
mesure infractions_graves "$serieuses"
conclure "${total} politique(s) active(s), ${infractions} infraction(s)"
