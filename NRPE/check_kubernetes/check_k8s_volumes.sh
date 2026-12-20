#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_volumes.sh
# Description : Surveille le stockage persistant Kubernetes : demandes de volume
#               non satisfaites, volumes en échec et volumes libérés qui
#               immobilisent de la capacité
# Date        : 2026-08-06
# Version     : 1.1
# Usage       : ./check_k8s_volumes.sh -m <demandes|volumes|orphelins>
#               [-n <namespace>] [-A] [-k <kubeconfig>] [-C <contexte>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="demandes"
namespace=""
tous_namespaces=0
kubeconfig=""
contexte=""
seuil_warning=1
seuil_critical=1
libelle="Volumes Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        demandes  PVC qui ne sont pas à l'état Bound (défaut)
        volumes   PV en état Failed
        orphelins PV en état Released, dont l'espace reste immobilisé
  -n  Namespace ciblé (mode demandes, défaut : tous)
  -A  Tous les namespaces (défaut)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq.
AIDE
}

while getopts "m:n:k:C:w:c:l:t:Ah" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
        A) tous_namespaces=1 ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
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

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")

if [[ "$mode" == "demandes" ]]; then
    # kubectl refuse --all-namespaces avant la sous-commande : la portée suit le type d'objet
    portee=(--all-namespaces)
    [[ -n "$namespace" ]] && portee=(-n "$namespace")
    objet="pvc"
else
    portee=()
    objet="pv"
fi

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$objet" "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

total=$(echo "$sortie" | jq -r '[.items[]?] | length')
[[ "${total:-0}" -eq 0 ]] && { echo "OK - ${libelle} : aucun volume déclaré | 'volumes'=0;;;0"; exit $OK; }

case "$mode" in
    demandes)
        anormaux=$(echo "$sortie" | jq -r '[.items[]? | select(.status.phase != "Bound")] | length')
        noms=$(echo "$sortie" | jq -r '[.items[]? | select(.status.phase != "Bound") | (.metadata.namespace + "/" + .metadata.name + "(" + (.status.phase // "?") + ")")] | join(" ")' | cut -c1-150)
        sujet="demande(s) de volume non satisfaite(s)"
        metrique="pvc_non_lies"
        ;;
    volumes)
        anormaux=$(echo "$sortie" | jq -r '[.items[]? | select(.status.phase == "Failed")] | length')
        noms=$(echo "$sortie" | jq -r '[.items[]? | select(.status.phase == "Failed") | .metadata.name] | join(" ")' | cut -c1-150)
        sujet="volume(s) en échec"
        metrique="pv_en_echec"
        ;;
    orphelins)
        anormaux=$(echo "$sortie" | jq -r '[.items[]? | select(.status.phase == "Released")] | length')
        noms=$(echo "$sortie" | jq -r '[.items[]? | select(.status.phase == "Released") | .metadata.name] | join(" ")' | cut -c1-150)
        sujet="volume(s) libéré(s) non recyclé(s)"
        metrique="pv_liberes"
        ;;
    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (demandes, volumes, orphelins)"
        exit $UNKNOWN
        ;;
esac

perfdata="'${metrique}'=${anormaux};${seuil_warning};${seuil_critical};0 'volumes'=${total};;;0"

if [[ "${anormaux:-0}" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${anormaux}/${total} ${sujet} : ${noms} | ${perfdata}"; exit $CRITICAL
elif [[ "${anormaux:-0}" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${anormaux}/${total} ${sujet} : ${noms} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${total} volume(s), aucun problème | ${perfdata}"
exit $OK
