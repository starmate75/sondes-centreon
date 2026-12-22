#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_rook.sh
# Description : Surveille un stockage Ceph piloté par Rook dans Kubernetes :
#               santé de la grappe, occupation, état des réserves et opérateur
#               qui ne la contrôle plus
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_rook.sh [-k <valeur>] [-K <valeur>] [-n <valeur>]
#               [-E <valeur>] [-w <n>] [-c <n>] [-a <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Tout est lu dans les objets Kubernetes : ni conteneur d'outils Ceph, ni clé
# d'administration. Ceph passe en lecture seule à 95 % d'occupation, et la
# perte d'un disque suffit à franchir la marche : d'où des seuils bas.
#
# Droits de lecture du compte (RBAC) : ressources de ceph.rook.io
#
# Contrôles :
#   - HEALTH_ERR → CRITICAL ; HEALTH_WARN → WARNING, avec les motifs donnés par
#     Ceph
#   - occupation ≥ -w / -c (défaut 75 / 85 %)
#   - réserve de blocs, système de fichiers ou stockage objet en échec →
#     CRITICAL
#   - dernier contrôle par l'opérateur plus vieux que -a minutes (défaut 15) →
#     WARNING : l'état affiché n'est plus sûr
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tolérer un avertissement connu :
#   ./check_k8s_rook.sh -E 'POOL_NO_REDUNDANCY'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_rook]=/usr/lib/nagios/plugins/check_k8s_rook.sh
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
seuil_warning=75
seuil_critical=85
age=15
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -w  Occupation avant WARNING, en % (défaut 75)
  -c  Occupation avant CRITICAL, en % (défaut 85)
  -a  Âge maximal du dernier contrôle de Ceph par l'opérateur, en minutes
      (défaut 15)
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "k:K:n:E:w:c:a:t:h" opt; do
    case $opt in
        k) kubeconfig="$OPTARG" ;;
        K) contexte="$OPTARG" ;;
        n) espace="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        a) age="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical age delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in kubectl jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Rook Ceph"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

lire_kube grappes get cephclusters.ceph.rook.io "${portee[@]}" -o json
total=0; occupation_maximale=0
while IFS="$SEP" read -r nom sante phase utilise capacite controle detail; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    case $sante in
        HEALTH_OK) ;;
        HEALTH_ERR) signaler $CRITICAL "${nom} en erreur : ${detail}" ;;
        HEALTH_WARN) [[ -n "$detail" ]] && signaler $WARNING "${nom} : ${detail}" ;;
        *) signaler $CRITICAL "${nom} sans état de santé (phase ${phase:-inconnue})" ;;
    esac
    [[ "$phase" == "Failure" ]] && signaler $CRITICAL "${nom} : l'opérateur n'arrive pas à la configurer"
    if (( capacite > 0 )); then
        part=$((utilise * 100 / capacite))
        (( part > occupation_maximale )) && occupation_maximale=$part
        comparer "$part" "$seuil_warning" "$seuil_critical" "${nom} occupée à ${part} % ($(octets "$utilise") sur $(octets "$capacite"))"
    fi
    (( controle >= age * 60 )) && signaler $WARNING "${nom} : dernier contrôle il y a $(duree "$controle"), opérateur arrêté ?"
done < <(jq -r --arg exclusion "$exclusion" "${DATES}${CONDITIONS}"'
    .items[] | [nom, (.status.ceph.health // ""), (.status.phase // ""), (.status.ceph.capacity.bytesUsed // 0), (.status.ceph.capacity.bytesTotal // 0), (.status.ceph.lastChecked | age),
      ([(.status.ceph.details // {}) | to_entries[] | select($exclusion == "" or (.key | test($exclusion) | not)) | "\(.key) (\(.value.message | court))"] | join(", "))]
    | map(tostring) | join("\u001f")' <<< "$grappes")
wait $! || lecture_ratee
(( total == 0 )) && { echo "UNKNOWN - ${prefixe} : aucune grappe Ceph déclarée"; exit $UNKNOWN; }
lire_kube reserves get cephblockpools.ceph.rook.io,cephfilesystems.ceph.rook.io,cephobjectstores.ceph.rook.io "${portee[@]}" -o json
nombre=0
while IFS="$SEP" read -r type nom phase; do
    [[ -z "$nom" ]] && continue
    nombre=$((nombre + 1))
    [[ "$phase" == "Failure" || "$phase" == "ReconcileFailed" ]] && signaler $CRITICAL "${type} ${nom} en échec"
done < <(jq -r "$CONDITIONS"'.items[] | [.kind, nom, (.status.phase // "")] | join("\u001f")' <<< "$reserves")
wait $! || lecture_ratee
mesure occupation "$occupation_maximale" "%" "$seuil_warning" "$seuil_critical"
mesure reserves "$nombre"
conclure "${total} grappe(s) Ceph saine(s), occupée(s) à ${occupation_maximale} %, ${nombre} réserve(s)"
