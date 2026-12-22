#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_webhooks.sh
# Description : Vérifie les webhooks d'admission d'un cluster Kubernetes : un
#               webhook obligatoire dont le service ne répond plus bloque toute
#               création ou modification d'objet
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_webhooks.sh [-k <valeur>] [-K <valeur>]
#               [-E <valeur>] [-j <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# C'est l'une des pannes les plus déroutantes d'un cluster : les applications
# en place tournent, mais plus aucun pod ne démarre, parce qu'un outil de
# contrôle (Kyverno, Gatekeeper, cert-manager…) est arrêté et que son webhook
# est déclaré obligatoire (failurePolicy: Fail).
#
# Beaucoup d'opérateurs signent eux-mêmes leurs webhooks avec un certificat
# d'une semaine, renouvelé la veille : c'est pourquoi l'expiration proche
# n'alerte pas par défaut.
#
# Droits de lecture du compte (RBAC) : validatingwebhookconfigurations,
# mutatingwebhookconfigurations, services, endpointslices
#
# Contrôles :
#   - webhook obligatoire (Fail) dont le service est absent ou sans pod prêt →
#     CRITICAL
#   - webhook facultatif (Ignore) dans le même cas → WARNING : les contrôles ne
#     sont plus appliqués
#   - autorité de certification du webhook expirée → CRITICAL ou WARNING selon
#     le même critère ; dans moins de -j jours (facultatif) → WARNING
#   - webhooks appelés par URL externe : comptés, non vérifiés
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer un webhook connu :
#   ./check_k8s_webhooks.sh -E '^mon-webhook'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_webhooks]=/usr/lib/nagios/plugins/check_k8s_webhooks.sh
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
exclusion=""
jours=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -j  Jours avant l'expiration de l'autorité d'un webhook pour WARNING (défaut
      0 : seulement une fois expirée)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:j:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout openssl base64; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Webhooks d'admission"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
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

lire_kube webhooks get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json
lire_kube services get services -A -o json
lire_kube tranches get endpointslices.discovery.k8s.io -A -o json
declare -A signales
total=0; externes=0; obligatoires=0; autorites_vues=" "
while IFS="$SEP" read -r nom politique cible existe pret autorite; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1)); gravite=$WARNING; suite="ses contrôles ne sont plus appliqués"
    [[ "$politique" == "Fail" ]] && { obligatoires=$((obligatoires + 1)); gravite=$CRITICAL; suite="les créations qu'il contrôle sont refusées"; }
    # Une configuration déclare souvent dix webhooks vers le même service : une alerte suffit
    if [[ -z "$cible" ]]; then externes=$((externes + 1))
    elif [[ "$pret" != "true" && -z "${signales["${nom%%/*} ${cible} ${politique}"]:-}" ]]; then
        signales["${nom%%/*} ${cible} ${politique}"]=1
        manque="sans pod prêt"
        [[ "$existe" != "true" ]] && manque="introuvable"
        signaler $gravite "${nom%%/*} : service ${cible} ${manque}, ${suite}"
    fi
    [[ -z "$autorite" || "$autorites_vues" == *" ${nom%%/*}:${autorite:0:400} "* ]] && continue
    autorites_vues+="${nom%%/*}:${autorite:0:400} "
    fin=$(base64 -d <<< "$autorite" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null)
    fin=$(date -d "${fin#notAfter=}" +%s 2>/dev/null) || continue
    [[ -z "$fin" ]] && continue
    restant=$(((fin - $(date +%s)) / 86400))
    if (( fin <= $(date +%s) )); then signaler $gravite "${nom%%/*} : autorité de certification expirée, ${suite}"
    elif (( restant < jours )); then signaler $WARNING "${nom%%/*} : autorité de certification expire dans ${restant} j"; fi
done < <(jq -rn '
    input as $webhooks | input as $services | input as $tranches
    | (reduce $services.items[] as $s ({}; .[$s.metadata.namespace + "/" + $s.metadata.name] = true)) as $existants
    | (reduce ($tranches.items[] | select(any(.endpoints[]?; .conditions.ready != false))) as $t ({}; .[$t.metadata.namespace + "/" + ($t.metadata.labels["kubernetes.io/service-name"] // "")] = true)) as $servis
    | $webhooks.items[] | .metadata.name as $config | .webhooks[]?
    | (if .clientConfig.service then .clientConfig.service.namespace + "/" + .clientConfig.service.name else "" end) as $cible
    | [($config + "/" + .name), (.failurePolicy // "Fail"), $cible, ($existants[$cible] // false), ($servis[$cible] // false), (.clientConfig.caBundle // "")]
    | map(tostring) | join("\u001f")' <<< "${webhooks}${services}${tranches}")
wait $! || lecture_ratee
mesure webhooks "$total"
mesure webhooks_obligatoires "$obligatoires"
conclure "${total} webhook(s) dont ${obligatoires} obligatoire(s), tous joignables$( (( externes > 0 )) && echo ", ${externes} externe(s) non vérifié(s)")"
