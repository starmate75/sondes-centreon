#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_deploiements.sh
# Description : Compare les répliques désirées et disponibles des déploiements,
#               StatefulSets et DaemonSets Kubernetes, et détecte les
#               déploiements bloqués en cours de mise à jour
# Date        : 2026-08-06
# Version     : 1.1
# Usage       : ./check_k8s_deploiements.sh [-T <deployments|statefulsets|daemonsets>]
#               [-n <namespace>] [-A] [-k <kubeconfig>] [-C <contexte>]
#               [-E <regex_exclusion>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

type_objet="deployments"
namespace=""
tous_namespaces=0
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=1
seuil_critical=1
libelle=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -T  Type d'objet : deployments (défaut), statefulsets, daemonsets
  -n  Namespace ciblé (défaut : tous)
  -A  Tous les namespaces (défaut)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les objets dont le nom correspond à cette regex
  -w  Seuil warning en nombre d'objets incomplets (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq.
AIDE
}

while getopts "T:n:k:C:E:w:c:l:t:Ah" opt; do
    case $opt in
        T) type_objet="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
        A) tous_namespaces=1 ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v kubectl >/dev/null 2>&1 || { echo "UNKNOWN - kubectl introuvable"; exit $UNKNOWN; }
command -v jq      >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
case "$type_objet" in
    deployments|statefulsets|daemonsets) ;;
    *) echo "UNKNOWN - Type inconnu : ${type_objet} (deployments, statefulsets, daemonsets)"; exit $UNKNOWN ;;
esac
[[ -z "$libelle" ]] && libelle="Kubernetes ${type_objet}"

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
# kubectl refuse --all-namespaces avant la sous-commande : la portée suit le type d'objet
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$type_objet" "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# Les DaemonSets expriment leur cible par nombre de nœuds, pas par replicas
if [[ "$type_objet" == "daemonsets" ]]; then
    lignes=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '
        .items[]
        | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
        | [ (.metadata.namespace + "/" + .metadata.name),
            (.status.desiredNumberScheduled // 0),
            (.status.numberReady // 0),
            "false" ] | @tsv')
else
    # Seuls les Deployments portent un délai de progression (progressDeadlineSeconds)
    lignes=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '
        .items[]
        | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
        | [ (.metadata.namespace + "/" + .metadata.name),
            (.spec.replicas // 0),
            (.status.readyReplicas // 0),
            ([.status.conditions[]? | select(.type == "Progressing" and .reason == "ProgressDeadlineExceeded")] | length > 0 | tostring) ] | @tsv')
fi

[[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun objet ne correspond"; exit $UNKNOWN; }

total=0; incomplets=""; totalement_indisponibles=0
while IFS=$'\t' read -r nom desire pret bloque; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    # Un objet volontairement mis à zéro réplique n'est pas une anomalie
    [[ "${desire:-0}" -eq 0 ]] && continue
    # Mise à jour bloquée : les anciennes répliques servent encore, la nouvelle version ne démarre pas
    if [[ "$bloque" == "true" ]]; then
        incomplets+="${nom}(deploiement_bloque) "
        [[ "${pret:-0}" -eq 0 ]] && totalement_indisponibles=$((totalement_indisponibles + 1))
    elif [[ "${pret:-0}" -lt "${desire:-0}" ]]; then
        incomplets+="${nom}(${pret}/${desire}) "
        [[ "${pret:-0}" -eq 0 ]] && totalement_indisponibles=$((totalement_indisponibles + 1))
    fi
done <<< "$lignes"

nombre=$(echo "$incomplets" | wc -w)
perfdata="'objets_incomplets'=${nombre};${seuil_warning};${seuil_critical};0 'objets'=${total};;;0 'totalement_indisponibles'=${totalement_indisponibles};;;0"

# Un objet sans aucune réplique prête est une interruption de service, pas une dégradation
if [[ "$totalement_indisponibles" -gt 0 ]]; then
    echo "CRITICAL - ${libelle} : ${totalement_indisponibles} objet(s) sans aucune réplique disponible : $(echo "$incomplets" | cut -c1-150)| ${perfdata}"
    exit $CRITICAL
fi
if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${total} objet(s) incomplets : $(echo "$incomplets" | cut -c1-150)| ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${total} objet(s) incomplets : $(echo "$incomplets" | cut -c1-150)| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${total} objet(s), toutes les répliques disponibles | ${perfdata}"
exit $OK
