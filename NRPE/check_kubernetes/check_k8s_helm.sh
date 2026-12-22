#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_helm.sh
# Description : Surveille les versions déployées par Helm dans un cluster
#               Kubernetes : mise à jour en échec, et opération interrompue qui
#               bloque toutes les suivantes
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k8s_helm.sh [-k <valeur>] [-K <valeur>] [-n <valeur>]
#               [-E <valeur>] [-m <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une chaîne de déploiement tuée en plein helm upgrade laisse la version en «
# pending-upgrade » : chaque tentative suivante échoue avec « another operation
# is in progress », jusqu'à un helm rollback à la main.
#
# La commande helm n'est pas nécessaire. Seules les étiquettes des secrets de
# Helm sont lues, jamais leur contenu ; le stockage en ConfigMap ou en base SQL
# n'est pas vu.
#
# Droits de lecture du compte (RBAC) : secrets (list)
#
# Contrôles :
#   - dernière opération en échec : WARNING si une version précédente tourne
#     encore, CRITICAL si aucune n'a jamais abouti
#   - opération en cours depuis -m minutes (défaut 20) → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Un seul espace de noms :
#   ./check_k8s_helm.sh -n production
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k8s_helm]=/usr/lib/nagios/plugins/check_k8s_helm.sh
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
minutes=20
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -k  Fichier kubeconfig (défaut : celui du compte)
  -K  Contexte du kubeconfig
  -n  Espace de noms (défaut : tous)
  -E  Expression régulière des objets à ignorer, « espace/nom »
  -m  Durée d'une opération en cours avant CRITICAL, en minutes (défaut 20)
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

prefixe="Helm"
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

lire_kube donnees get secrets "${portee[@]}" -l owner=helm -L name,status,version,modifiedAt,createdAt --no-headers
total=0; echecs=0; bloquees=0
while IFS="$SEP" read -r nom statut version date abouti; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $statut in
        failed)
            echecs=$((echecs + 1))
            if (( abouti == 1 )); then signaler $WARNING "${nom} : révision ${version} en échec, une révision précédente a tourné"
            else signaler $CRITICAL "${nom} : aucune révision n'a abouti (${version} en échec)"; fi ;;
        pending-*|uninstalling)
            depuis=$(($(date +%s) - date))
            (( depuis >= minutes * 60 )) && { bloquees=$((bloquees + 1)); signaler $CRITICAL "${nom} : révision ${version} bloquée en ${statut} depuis $(duree "$depuis")"; } ;;
    esac
done < <(awk -v espace="$espace" -v sep="$SEP" '
    {
        # Une étiquette absente laisse sa colonne vide : modifiedAt manque à la
        # première révision, createdAt prend alors sa place
        d = (espace == "") ? 1 : 0
        nom = (d ? $1 : espace) "/" $(5 + d); statut = $(6 + d); version = $(7 + d) + 0; date = $(8 + d) + 0
        if (statut == "deployed" || statut == "superseded") abouti[nom] = 1
        if (version > derniere[nom]) { derniere[nom] = version; etats[nom] = statut; dates[nom] = date }
    }
    END { for (n in derniere) print n sep etats[n] sep derniere[n] sep dates[n] sep (abouti[n] + 0) }' <<< "$donnees" | sort)
mesure versions "$total"
mesure versions_en_echec "$echecs" "" 1
mesure operations_bloquees "$bloquees" "" "" 1
conclure "${total} application(s) déployée(s) par Helm, aucune en échec"
