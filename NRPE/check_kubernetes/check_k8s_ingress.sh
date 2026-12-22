#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_ingress.sh
# Description : Vérifie les Ingress d'un cluster Kubernetes : service de
#               destination absent ou sans pod prêt, classe inconnue, adresse
#               jamais attribuée et secret TLS manquant
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_ingress.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-a <n>] [-T] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un Ingress reste accepté par l'API quand son service n'existe plus ou n'a
# plus de pod prêt : seuls les visiteurs voient l'erreur 503.
#
# Droits de lecture du compte (RBAC) : ingresses, ingressclasses, services,
# endpointslices ; secrets avec -T
#
# Contrôles :
#   - service de destination introuvable, ou sans aucun pod prêt → CRITICAL
#   - classe d'Ingress inconnue du cluster → CRITICAL (aucun contrôleur ne le
#     traite)
#   - aucune adresse attribuée au bout de -a minutes (défaut 10) → WARNING
#   - avec -T, secret TLS référencé mais absent → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Avec le contrôle des secrets TLS :
#   ./check_k8s_ingress.sh -n production -T
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_ingress]=/usr/lib/nagios/plugins/check_k8s_ingress.sh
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
age=10
tls=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -a  Âge d'un Ingress sans adresse avant WARNING, en minutes (défaut 10)
  -T  Vérifier aussi l'existence des secrets TLS (droit de lister les secrets
      exigé)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:a:Tt:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        a) age="$OPTARG" ;;
        T) tls=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Ingress"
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

lire_kube ingress get ingresses.networking.k8s.io "${portee[@]}" -o json
lire_kube classes get ingressclasses -o json
lire_kube services get services "${portee[@]}" -o json
lire_kube tranches get endpointslices.discovery.k8s.io "${portee[@]}" -o json
secrets=""
(( tls == 1 )) && lire_kube secrets get secrets "${portee[@]}" --field-selector type=kubernetes.io/tls --no-headers -o custom-columns=E:.metadata.namespace,N:.metadata.name
total=$(jq --arg exclusion "$exclusion" '[.items[] | (.metadata.namespace + "/" + .metadata.name) | select($exclusion == "" or (test($exclusion) | not))] | length' <<< "$ingress")
while IFS="$SEP" read -r gravite nom texte; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    signaler "$gravite" "${nom} : ${texte}"
done < <(jq -rn "$DATES"'
    input as $ingress | input as $classes | input as $services | input as $tranches | input as $secrets
    | ([$classes.items[].metadata.name]) as $connues
    | ([$services.items[] | {key: (.metadata.namespace + "/" + .metadata.name), value: (.spec.type // "ClusterIP")}] | from_entries) as $existants
    | (reduce ($tranches.items[] | select(any(.endpoints[]?; .conditions.ready != false))) as $t ({}; .[$t.metadata.namespace + "/" + ($t.metadata.labels["kubernetes.io/service-name"] // "")] = true)) as $servis
    | $ingress.items[] | .metadata.namespace as $espace | ($espace + "/" + .metadata.name) as $nom
    | (.spec.ingressClassName // .metadata.annotations["kubernetes.io/ingress.class"] // "") as $classe
    | (if .spec.ingressClassName != null and ($connues | index($classe) | not) then [2, $nom, "classe « \($classe) » inconnue, aucun contrôleur ne le traite"] else empty end),
      (if ((.status.loadBalancer.ingress // []) | length) == 0 and (.metadata.creationTimestamp | age) > ($age * 60) then [1, $nom, "aucune adresse attribuée"] else empty end),
      ([.spec.defaultBackend.service.name // empty, (.spec.rules[]?.http.paths[]?.backend.service.name // empty)] | unique[]
        | ($espace + "/" + .) as $cle
        | if $existants[$cle] == null then [2, $nom, "service \(.) introuvable"]
          elif $existants[$cle] != "ExternalName" and $servis[$cle] != true then [2, $nom, "service \(.) sans aucun pod prêt"] else empty end),
      (if $tls == 1 then (.spec.tls[]?.secretName // empty | . as $s | select(($secrets | index($espace + "/" + $s)) == null) | [2, $nom, "secret TLS \($s) absent"]) else empty end)
    | map(tostring) | join("\u001f")' --argjson age "$age" --argjson tls "$tls" \
    <<< "${ingress}${classes}${services}${tranches}$(awk 'NF == 2 { print $1 "/" $2 }' <<< "$secrets" | jq -Rs 'split("\n") | map(select(. != ""))')")
wait $! || lecture_ratee
mesure ingress "$total"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${total} Ingress, tous reliés à un service qui répond"
