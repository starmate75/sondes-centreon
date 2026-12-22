#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_remplissage_volumes.sh
# Description : Mesure le remplissage réel des volumes persistants montés dans
#               un cluster Kubernetes, en espace et en inodes, tel que le voit
#               le kubelet de chaque nœud
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_remplissage_volumes.sh [-k <valeur>] [-K <valeur>]
#               [-n <valeur>] [-E <valeur>] [-w <n>] [-c <n>] [-i <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'objet PersistentVolumeClaim donne la taille demandée, jamais la place
# occupée : un volume plein ne se voit ni dans kubectl get pvc, ni dans l'état
# du pod. Seul le kubelet du nœud qui le monte connaît la mesure.
#
# Un volume de type répertoire local (local-path, hostPath) renvoie
# l'occupation du disque entier du nœud. Un volume qu'aucun pod ne monte n'est
# pas mesurable.
#
# Droits de lecture du compte (RBAC) : nodes, nodes/proxy
#
# Contrôles :
#   - occupation d'un volume ≥ -w / -c (défaut 80 / 90 %)
#   - inodes occupés ≥ -i (défaut 90 %) → CRITICAL
#   - nœud illisible → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Volumes de production, seuils plus hauts :
#   ./check_k8s_remplissage_volumes.sh -n production -w 85 -c 95
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_remplissage_volumes]=/usr/lib/nagios/plugins/check_k8s_remplissage_volumes.sh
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
seuil_warning=80
seuil_critical=90
inodes_critical=90
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Occupation d'un volume avant WARNING, en % (défaut 80)
  -c  Occupation d'un volume avant CRITICAL, en % (défaut 90)
  -i  Inodes occupés avant CRITICAL, en % (défaut 90)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:w:c:i:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        i) inodes_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical inodes_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Remplissage des volumes"
options_kube=()
[[ -n "$kubeconfig" ]] && options_kube+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte" ]] && options_kube+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$espace" ]] && portee=(-n "$espace")
journal_kube=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$journal_kube" "$dossier"' EXIT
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

# Lit une route de l'agent kubelet de chaque nœud, huit à la fois, à travers
# l'API ; un fichier par nœud dans « dossier ». $1 : route
lire_noeuds() {
    local reste_noeuds
    lire_kube noeuds get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}'
    reste_noeuds=$((BUDGET - SECONDS))
    (( reste_noeuds > delai )) && reste_noeuds=$delai
    export route="$1" dossier reste_noeuds
    # shellcheck disable=SC2016
    xargs -r -P 8 -I{} bash -c 'timeout "$reste_noeuds" kubectl "${@:2}" get --raw "/api/v1/nodes/$1/proxy${route}" > "${dossier}/$1" 2> "${dossier}/$1.erreur" || rm -f "${dossier}/$1"' _ {} "${options_kube[@]}" <<< "$noeuds"
    local noeud muets=0 total_noeuds=0 refus=""
    while read -r noeud; do
        [[ -z "$noeud" ]] && continue
        total_noeuds=$((total_noeuds + 1))
        [[ -s "${dossier}/${noeud}" ]] && continue
        muets=$((muets + 1))
        grep -qi forbidden "${dossier}/${noeud}.erreur" && refus="droit nodes/proxy exigé"
    done <<< "$noeuds"
    if (( muets == total_noeuds )); then
        echo "UNKNOWN - ${prefixe} : aucun nœud lu (${refus:-$(head -1 "${dossier}/${noeud}.erreur" | tr '|' '/' | cut -c1-140)})"
        exit $UNKNOWN
    fi
    (( muets > 0 )) && signaler $UNKNOWN "${muets} nœud(s) sur ${total_noeuds} illisible(s)"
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

lire_noeuds /stats/summary
total=0; maximum=0
while IFS="$SEP" read -r nom part part_inodes utilise capacite; do
    [[ -z "$nom" ]] && continue
    [[ -n "$espace" && "$nom" != "${espace}/"* ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    (( part > maximum )) && maximum=$part
    comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} plein à ${part} % ($(octets "$utilise") sur $(octets "$capacite"))"
    comparer "$part_inodes" "" "$inodes_critical" "${nom} : ${part_inodes} % des inodes occupés"
done < <(find "$dossier" -type f ! -name '*.erreur' -exec cat {} + | jq -rs '
    [.[].pods[]?.volume[]? | select(.pvcRef != null and (.capacityBytes // 0) > 0)]
    | unique_by(.pvcRef.namespace + "/" + .pvcRef.name) | .[]
    | [(.pvcRef.namespace + "/" + .pvcRef.name),
       ((.capacityBytes - (.availableBytes // (.capacityBytes - .usedBytes))) * 100 / .capacityBytes | floor),
       (if (.inodes // 0) > 0 then ((.inodesUsed // 0) * 100 / .inodes | floor) else 0 end),
       (.capacityBytes - (.availableBytes // (.capacityBytes - .usedBytes))), .capacityBytes]
    | map(tostring) | join("\u001f")')
wait $! || lecture_ratee
(( total == 0 && etat == OK )) && conclure "aucun volume persistant monté"
mesure volumes "$total"
mesure occupation_maximale "$maximum" "%" "$seuil_warning" "$seuil_critical"
conclure "${total} volume(s) monté(s), le plus rempli à ${maximum} %"
