#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_capacite.sh
# Description : Surveille la capacité d'un cluster Kubernetes : réservations CPU
#               et mémoire (requests) et nombre de pods par nœud rapportés à
#               l'allouable, autoscalers (HPA) saturés ou privés de métriques
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_k8s_capacite.sh -m <cpu|memoire|pods|hpa>
#               [-k <kubeconfig>] [-C <contexte>] [-E <regex_exclusion>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# awk formaterait les décimales avec une virgule sous une locale française
export LC_ALL=C

mode="cpu"
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=""
seuil_critical=""
libelle="Capacité Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        cpu     CPU réservé (requests) sur le nœud le plus chargé, en % de
                l'allouable (défaut)
        memoire mémoire réservée sur le nœud le plus chargé, en %
        pods    nombre de pods sur le nœud le plus rempli, en % de sa limite
        hpa     autoscalers bloqués à leur maximum (WARNING) ou incapables de
                lire leurs métriques ou de mettre à l'échelle (CRITICAL)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les nœuds (cpu, memoire, pods) ou les HPA dont le nom
      correspond à cette regex
  -w  Seuil warning en % (défaut 80)
  -c  Seuil critical en % (défaut 90)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Ce sont les réservations, et non la consommation réelle, qui décident du
placement : un nœud réservé à 100 % refuse tout nouveau pod même au repos.
Prérequis : kubectl et jq.
AIDE
}

while getopts "m:k:C:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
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
[[ -z "$seuil_warning"  ]] && seuil_warning=80
[[ -z "$seuil_critical" ]] && seuil_critical=90

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")

lire_json() {
    local sortie code
    sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$@" -o json 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; return 1; }
    if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"; return 1
    fi
    echo "$sortie"
}

case "$mode" in
    cpu|memoire|pods)
        noeuds=$(lire_json nodes) || { echo "$noeuds"; exit $CRITICAL; }
        pods=$(lire_json pods --all-namespaces --field-selector=status.phase!=Succeeded,status.phase!=Failed) || { echo "$pods"; exit $CRITICAL; }
        case "$mode" in
            cpu)     ressource="cpu" ;;
            memoire) ressource="memory" ;;
            pods)    ressource="pods" ;;
        esac

        # Une ligne par nœud : nom, réservé, allouable, dans l'unité de base (cœurs, octets, pods).
        # Réservation d'un pod = max(somme des conteneurs, plus gros conteneur d'init) + overhead,
        # comme le calcule l'ordonnanceur. Les deux documents passent par stdin : en
        # argument (--argjson), la liste des pods dépasserait la limite de 128 Kio
        lignes=$(printf '%s\n%s\n' "$noeuds" "$pods" | jq -rs \
                  --arg ressource "$ressource" --arg exclusion "$exclusion" --arg sep "$SEP" '
            .[0] as $noeuds | .[1] as $pods
            |
            def quantite:
                if . == null then 0
                elif type == "number" then .
                else (capture("^(?<n>[0-9.eE+-]+)(?<u>[a-zA-Z]*)$") // {n: "0", u: ""}) as $q
                     | ($q.n | tonumber) * ({"": 1, "m": 0.001, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12,
                         "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511627776}[$q.u] // 1)
                end;
            def reservation:
                if $ressource == "pods" then 1
                else ([.spec.containers[]? | .resources.requests[$ressource] | quantite] | add // 0) as $somme
                     | ([.spec.initContainers[]? | .resources.requests[$ressource] | quantite] | max // 0) as $init
                     | ([$somme, $init] | max) + (.spec.overhead[$ressource] | quantite)
                end;
            ($pods.items | map(select(.spec.nodeName != null)) | group_by(.spec.nodeName)
             | map({key: .[0].spec.nodeName, value: (map(reservation) | add)}) | from_entries) as $reserve
            | $noeuds.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | [ .metadata.name, ($reserve[.metadata.name] // 0), (.status.allocatable[$ressource] | quantite) ]
            | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun nœud ne correspond"; exit $UNKNOWN; }

        pire=$(echo "$lignes" | awk -F"$SEP" '$3 > 0 { t = $2 * 100 / $3; if (n == 0 || t > m) { m = t; d = $1; r = $2; a = $3 } n++ }
            END { if (n) printf "%.1f%s%s%s%s%s%s%s%d", m, FS, d, FS, r, FS, a, FS, n }')
        [[ -z "$pire" ]] && { echo "UNKNOWN - ${libelle} : allouable illisible"; exit $UNKNOWN; }
        IFS="$SEP" read -r taux noeud reserve allouable nombre <<< "$pire"

        case "$mode" in
            cpu)     lisible=$(awk -v r="$reserve" -v a="$allouable" 'BEGIN{ printf "%dm sur %dm", r*1000, a*1000 }'); sujet="CPU réservé" ;;
            memoire) lisible=$(awk -v r="$reserve" -v a="$allouable" 'BEGIN{ printf "%d Mio sur %d Mio", r/1048576, a/1048576 }'); sujet="mémoire réservée" ;;
            pods)    lisible="${reserve} pods sur ${allouable}"; sujet="pods" ;;
        esac
        perfdata="'${mode}_max'=${taux}%;${seuil_warning};${seuil_critical};0;100 'noeuds'=${nombre};;;0"
        detail="${sujet} à ${taux}% sur ${noeud} (${lisible}), nœud le plus chargé sur ${nombre}"
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${detail} | ${perfdata}"
        exit $OK
        ;;

    hpa)
        sortie=$(lire_json horizontalpodautoscalers --all-namespaces) || { echo "$sortie"; exit $CRITICAL; }
        # ScalingLimited/TooManyReplicas : la charge réclame plus que maxReplicas.
        # ScalingActive à False : métriques introuvables, l'HPA ne pilote plus rien
        lignes=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" --arg sep "$SEP" '.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | [ (.metadata.namespace + "/" + .metadata.name),
                ([.status.conditions[]? | select((.type == "ScalingActive" or .type == "AbleToScale") and .status == "False" and .reason != "ScalingDisabled") | .reason] | join(",")),
                ([.status.conditions[]? | select(.type == "ScalingLimited" and .status == "True" and .reason == "TooManyReplicas")] | length > 0 | tostring),
                (.status.currentReplicas // 0), .spec.maxReplicas ]
            | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun HPA | 'hpa'=0;;;0"; exit $OK; }

        total=0; bloques=""; satures=""
        while IFS="$SEP" read -r nom raisons limite actuel maximum; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            [[ -n "$raisons" ]] && bloques+="${nom}(${raisons}) "
            [[ "$limite" == "true" ]] && satures+="${nom}(${actuel}/${maximum}) "
        done <<< "$lignes"

        nb_bloques=$(echo "$bloques" | wc -w)
        nb_satures=$(echo "$satures" | wc -w)
        perfdata="'hpa_bloques'=${nb_bloques};;1;0 'hpa_satures'=${nb_satures};1;;0 'hpa'=${total};;;0"
        if [[ "$nb_bloques" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nb_bloques}/${total} HPA hors d'état de mettre à l'échelle : $(echo "${bloques}${satures}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nb_satures" -gt 0 ]]; then
            echo "WARNING - ${libelle} : ${nb_satures}/${total} HPA bloqué(s) à leur maximum : $(echo "$satures" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} HPA, tous dans leur plage | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (cpu, memoire, pods, hpa)"
        exit $UNKNOWN
        ;;
esac
