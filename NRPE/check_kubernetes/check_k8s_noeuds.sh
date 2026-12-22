#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_noeuds.sh
# Description : Vérifie l'état des nœuds d'un cluster Kubernetes : nœuds non
#               Ready, conditions de pression (disque, mémoire, PID) et nœuds
#               isolés par cordon ou en cours de drain
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_k8s_noeuds.sh -m <pret|pression|isoles> [-k <kubeconfig>]
#               [-C <contexte>] [-f <regex>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="pret"
kubeconfig=""
contexte=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle="Nœuds Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        pret     nœuds qui ne sont pas en état Ready (défaut)
        pression nœuds signalant une pression disque, mémoire ou PID
        isoles   nœuds non ordonnançables (cordon, drain)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -f  Ne considérer que les nœuds dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq, avec un accès en lecture au cluster.
AIDE
}

while getopts "m:k:C:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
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

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get nodes -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# Un champ vide décalerait les colonnes : bash fusionne les tabulations consécutives,
# d'où le tiret en guise de valeur nulle
lignes=$(echo "$sortie" | jq -r --arg filtre "$filtre" '
    .items[]
    | select($filtre == "" or (.metadata.name | test($filtre)))
    | ([.status.conditions[] | select(.type != "Ready" and .type != "EtcdIsVoter" and .status == "True") | .type]) as $alertes
    | [ .metadata.name,
        ([.status.conditions[] | select(.type == "Ready") | .status] | first // "Unknown"),
        (if ($alertes | length) == 0 then "-" else ($alertes | join(",")) end),
        (.spec.unschedulable // false | tostring) ]
    | @tsv')

[[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun nœud ne correspond"; exit $UNKNOWN; }

total=0; non_prets=""; sous_pression=""; isoles=""
while IFS=$'\t' read -r nom pret conditions non_ordonnancable; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    [[ "$pret" != "True" ]] && non_prets+="${nom} "
    [[ "$conditions" != "-" ]] && sous_pression+="${nom}(${conditions}) "
    [[ "$non_ordonnancable" == "true" ]] && isoles+="${nom} "
done <<< "$lignes"

case "$mode" in
    pret)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        nombre=$(echo "$non_prets" | wc -w)
        perfdata="'noeuds_non_prets'=${nombre};${seuil_warning};${seuil_critical};0 'noeuds'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} nœud(s) non Ready : ${non_prets}| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} nœud(s) non Ready : ${non_prets}| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} nœud(s), tous Ready | ${perfdata}"
        exit $OK
        ;;
    pression)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=2
        nombre=$(echo "$sous_pression" | wc -w)
        perfdata="'noeuds_sous_pression'=${nombre};${seuil_warning};${seuil_critical};0 'noeuds'=${total};;;0"
        # DiskPressure ou MemoryPressure précèdent l'éviction des pods
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} nœud(s) sous pression : $(echo "$sous_pression" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} nœud(s) sous pression : $(echo "$sous_pression" | cut -c1-140)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} nœud(s), aucune pression signalée | ${perfdata}"
        exit $OK
        ;;
    isoles)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=2
        nombre=$(echo "$isoles" | wc -w)
        perfdata="'noeuds_isoles'=${nombre};${seuil_warning};${seuil_critical};0 'noeuds'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} nœud(s) non ordonnançables : ${isoles}| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} nœud(s) non ordonnançables : ${isoles}| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} nœud(s), tous ordonnançables | ${perfdata}"
        exit $OK
        ;;
    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (pret, pression, isoles)"
        exit $UNKNOWN
        ;;
esac
