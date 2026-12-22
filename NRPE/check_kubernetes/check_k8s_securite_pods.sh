#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_securite_pods.sh
# Description : Audite l'isolation des pods Kubernetes : conteneurs
#               privilégiés, espaces de noms de l'hôte partagés, répertoires
#               sensibles de l'hôte montés et capacités dangereuses
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_securite_pods.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-c] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un pod privilégié, ou qui monte la racine ou le socket du moteur de
# conteneurs, vaut un accès root au nœud. Les composants réseau et stockage du
# cluster en ont besoin : leurs espaces de noms sont ignorés par défaut.
#
# Droits de lecture du compte (RBAC) : pods
#
# Contrôles :
#   - conteneur privilégié, ou socket containerd, CRI-O ou Docker monté →
#     WARNING, CRITICAL avec -c
#   - hostPID, hostIPC ou hostNetwork → WARNING
#   - répertoire sensible de l'hôte monté (/, /etc, /root, /var/lib/kubelet,
#     /proc…) → WARNING
#   - capacités SYS_ADMIN, SYS_PTRACE, SYS_MODULE, NET_ADMIN, DAC_READ_SEARCH,
#     BPF ou ALL ajoutées → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tolérer la collecte de métriques :
#   ./check_k8s_securite_pods.sh -E '^(kube-system|supervision)/'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_securite_pods]=/usr/lib/nagios/plugins/check_k8s_securite_pods.sh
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
exclusion="^(kube-system|kube-flannel|calico-system|cilium|metallb-system|longhorn-system|rook-ceph)/"
privileges_critical=0
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom » (défaut
      ^(kube-system|kube-flannel|calico-system|cilium|metallb-system|longhorn-system|rook-ceph)/)
  -c  Passer en CRITICAL les conteneurs privilégiés et les accès au moteur de
      conteneurs
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:ct:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        c) privileges_critical=1 ;;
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

prefixe="Isolation des pods"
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
total=$(jq --arg exclusion "$exclusion" '[.items[] | (.metadata.namespace + "/" + .metadata.name) | select($exclusion == "" or (test($exclusion) | not))] | length' <<< "$pods")
ecarts=0
while IFS="$SEP" read -r gravite nom textes; do
    [[ -z "$nom" ]] && continue
    ecarts=$((ecarts + 1))
    (( gravite == 2 && privileges_critical == 0 )) && gravite=1
    signaler "$gravite" "${nom} : ${textes}"
done < <(jq -r --arg exclusion "$exclusion" '
    [.items[] | (.metadata.namespace + "/" + ((.metadata.ownerReferences // [])[0].name // .metadata.name)) as $nom
     | select($exclusion == "" or ($nom | test($exclusion) | not)) | .spec
     | [(.containers + (.initContainers // []))[] | select(.securityContext.privileged == true) | [2, "conteneur privilégié \(.name)"]]
       + [.volumes[]?.hostPath.path // empty | select(test("(docker|containerd|crio)[^/]*[.]sock$")) | [2, "socket \(.) monté"]]
       + [.volumes[]?.hostPath.path // empty | select(test("^/(etc|root|proc|sys|boot|dev|home|var/lib/kubelet|var/lib/etcd|var/lib/containerd|var/lib/docker|var/run|run)?/?$")) | [1, "répertoire \(.) monté depuis le nœud"]]
       + [(if .hostPID then [1, "hostPID"] else empty end), (if .hostIPC then [1, "hostIPC"] else empty end), (if .hostNetwork then [1, "hostNetwork"] else empty end)]
       + [(.containers + (.initContainers // []))[] | .securityContext.capabilities.add[]? | ltrimstr("CAP_") | select(test("^(ALL|SYS_ADMIN|SYS_PTRACE|SYS_MODULE|NET_ADMIN|DAC_READ_SEARCH|BPF)$")) | [1, "capacité \(.)"]]
     | select(length > 0) | {nom: $nom, gravite: (map(.[0]) | max), textes: (map(.[1]) | unique | join(", "))}]
    | unique_by(.nom) | sort_by(-.gravite)[] | [(.gravite | tostring), .nom, .textes] | join("\u001f")' <<< "$pods")
wait $! || lecture_ratee
mesure pods "$total"
mesure charges_peu_isolees "$ecarts" "" 1
conclure "${total} pod(s) contrôlé(s), aucun accès privilégié à l'hôte"
