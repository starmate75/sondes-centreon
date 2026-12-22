#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_rbac.sh
# Description : Audite les droits d'un cluster Kubernetes : comptes
#               administrateurs du cluster non attendus et droits ouverts aux
#               utilisateurs anonymes
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_rbac.sh [-k <valeur>] [-K <valeur>] [-E <valeur>]
#               [-a <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La plupart des compromissions de cluster passent par un compte de service
# trop puissant. La sonde liste ceux qui sont liés au rôle cluster-admin, ou à
# un rôle qui donne tous les droits sur tout.
#
# Le groupe system:masters, administrateur par construction, et les comptes du
# plan de contrôle (system:…) ne sont pas signalés.
#
# Droits de lecture du compte (RBAC) : clusterroles, clusterrolebindings,
# rolebindings
#
# Contrôles :
#   - rôle lié à system:anonymous ou system:unauthenticated, hors rôle public
#     de découverte → CRITICAL
#   - administrateur du cluster absent de -a → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Déclarer les administrateurs connus :
#   ./check_k8s_rbac.sh -a '^(ServiceAccount:argocd/|Group:admins$)'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_rbac]=/usr/lib/nagios/plugins/check_k8s_rbac.sh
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
attendus=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -a  Expression régulière des administrateurs attendus, « Type:espace/nom » ou
      « Type:nom »
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:E:a:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        a) attendus="$OPTARG" ;;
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

prefixe="Droits du cluster"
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

lire_kube donnees get clusterroles,clusterrolebindings,rolebindings -A -o json
administrateurs=0; inattendus=0; ouverts=0
while IFS="$SEP" read -r genre liaison role sujet; do
    [[ -z "$sujet" ]] && continue
    [[ -n "$exclusion" && "$liaison" =~ $exclusion ]] && continue
    if [[ "$genre" == "anonyme" ]]; then
        ouverts=$((ouverts + 1)); signaler $CRITICAL "rôle ${role} ouvert à ${sujet} par ${liaison}"; continue
    fi
    administrateurs=$((administrateurs + 1))
    [[ -n "$attendus" && "$sujet" =~ $attendus ]] && continue
    inattendus=$((inattendus + 1)); signaler $WARNING "${sujet} administrateur du cluster par ${liaison}"
done < <(jq -r '
    ([.items[] | select(.kind == "ClusterRole" and any(.rules[]?; (.verbs // [] | index("*")) and (.resources // [] | index("*")) and (.apiGroups // [] | index("*")))) | .metadata.name] + ["cluster-admin"] | unique) as $puissants
    | .items[] | select(.kind | endswith("Binding")) | .kind as $genre | .roleRef.name as $role
    | ((.metadata.namespace // "") + (if .metadata.namespace then "/" else "" end) + .metadata.name) as $liaison
    | .subjects[]? | (.kind + ":" + (if .kind == "ServiceAccount" then .namespace + "/" else "" end) + .name) as $sujet
    | if (.name == "system:anonymous" or .name == "system:unauthenticated") and $role != "system:public-info-viewer" then ["anonyme", $liaison, $role, .name]
      elif $genre == "ClusterRoleBinding" and ($puissants | index($role)) and (.name | startswith("system:") | not) then ["admin", $liaison, $role, $sujet] else empty end
    | join("\u001f")' <<< "$donnees")
wait $! || lecture_ratee
mesure administrateurs "$administrateurs"
mesure administrateurs_inattendus "$inattendus" "" 1
mesure droits_anonymes "$ouverts" "" "" 1
conclure "${administrateurs} administrateur(s) du cluster, tous attendus, aucun droit anonyme"
