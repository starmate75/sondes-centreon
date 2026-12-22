#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_external_secrets.sh
# Description : Surveille External Secrets : coffres injoignables, secrets qui
#               ne se synchronisent plus et opérateur qui ne rafraîchit plus
#               rien
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_external_secrets.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand la synchronisation casse, le secret Kubernetes déjà créé reste en place
# : l'application tourne jusqu'à la prochaine rotation du mot de passe, puis
# tombe d'un coup.
#
# Droits de lecture du compte (RBAC) : externalsecrets, clusterexternalsecrets,
# secretstores, clustersecretstores (external-secrets.io)
#
# Contrôles :
#   - coffre (SecretStore) pas prêt → CRITICAL
#   - secret en échec depuis -m minutes (défaut 15) → CRITICAL, avec le message
#     de l'opérateur
#   - secret plus rafraîchi depuis trois fois son intervalle → WARNING :
#     opérateur arrêté ou saturé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un seul espace de noms :
#   ./check_k8s_external_secrets.sh -n production
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_external_secrets]=/usr/lib/nagios/plugins/check_k8s_external_secrets.sh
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
minutes=15
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -m  Durée d'un échec avant CRITICAL, en minutes (défaut 15)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:m:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        m) minutes="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in minutes delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="External Secrets"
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

lire_kube coffres get secretstores.external-secrets.io,clustersecretstores.external-secrets.io "${portee[@]}" -o json
lire_kube secrets get externalsecrets.external-secrets.io "${portee[@]}" -o json
nombre_coffres=0; total=0; echecs=0
while IFS="$SEP" read -r genre nom pret depuis retard texte; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    if [[ "$genre" == "coffre" ]]; then
        nombre_coffres=$((nombre_coffres + 1))
        [[ "$pret" == "True" ]] || signaler $CRITICAL "coffre ${nom} indisponible : ${texte:-aucun état}"
        continue
    fi
    total=$((total + 1))
    if [[ "$pret" != "True" ]]; then
        (( depuis < minutes * 60 )) && continue
        echecs=$((echecs + 1)); signaler $CRITICAL "secret ${nom} en échec depuis $(duree "$depuis") : ${texte:-aucun état}"
    elif [[ "$retard" != "0" ]]; then signaler $WARNING "secret ${nom} plus rafraîchi depuis $(duree "$retard")"; fi
done < <(jq -rn "${DATES}${CONDITIONS}"'
    # Intervalle au format Go (1h30m, 45s) en secondes
    def secondes: [scan("([0-9.]+)(h|m|s)") | (.[0] | tonumber) * ({h: 3600, m: 60, s: 1}[.[1]])] | add // 0;
    input as $coffres | input as $secrets
    | ($coffres.items[] | cond("Ready") as $c | ["coffre", nom, $c.status, 0, 0, ($c.message | court)]),
      ($secrets.items[] | cond("Ready") as $c | (.spec.refreshInterval // "1h" | tostring | secondes) as $i | (.status.refreshTime | age) as $vieux
        | ["secret", nom, $c.status, (($c.lastTransitionTime // .metadata.creationTimestamp) | age),
           (if $i > 0 and (.spec.refreshPolicy // "Periodic") == "Periodic" and $vieux > ([$i * 3, 600] | max) then $vieux else 0 end), ($c.message | court)])
    | map(tostring) | join("\u001f")' <<< "${coffres}${secrets}")
wait $! || lecture_ratee
mesure coffres "$nombre_coffres"
mesure secrets "$total"
mesure secrets_en_echec "$echecs" "" "" 1
conclure "${total} secret(s) synchronisé(s) depuis ${nombre_coffres} coffre(s)"
