#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_cni.sh
# Description : Surveille le réseau des pods d'un cluster Kubernetes : nœuds
#               dont le réseau est déclaré indisponible (tout CNI), composants
#               Calico vus par son opérateur, occupation des plages d'adresses
#               de pods et adresses attribuées sans pod (fuites d'IPAM)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_k8s_cni.sh -m <noeuds|calico|ipam> [-k <kubeconfig>]
#               [-C <contexte>] [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# awk formaterait les décimales avec une virgule sous une locale française
export LC_ALL=C

mode="noeuds"
kubeconfig=""
contexte=""
seuil_warning=80
seuil_critical=90
libelle="Réseau des pods"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        noeuds condition NetworkUnavailable des nœuds, valable pour tout CNI :
               un nœud sans réseau ne peut plus démarrer de pod (défaut)
        calico composants Calico (tigerastatus) dégradés ou indisponibles
        ipam   occupation des plages d'adresses de pods Calico, en % ;
               signale les adresses attribuées sans pod correspondant
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -w  Seuil warning du mode ipam, en % (défaut 80)
  -c  Seuil critical du mode ipam, en % (défaut 90)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq ; modes calico et ipam : Calico installé par son opérateur.
AIDE
}

while getopts "m:k:C:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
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

lire_json() {
    local sortie code
    sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$@" -o json 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; return 1; }
    if echo "$sortie" | grep -q "the server doesn't have a resource type"; then
        echo "UNKNOWN - ${libelle} : Calico (opérateur) absent de ce cluster"; return 2
    fi
    if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e '.items | type == "array"' >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"; return 1
    fi
    echo "$sortie"
}

abandonner() {
    echo "$1"
    [[ "$2" -eq 2 ]] && exit $UNKNOWN
    exit $CRITICAL
}

case "$mode" in
    noeuds)
        sortie=$(lire_json nodes) || abandonner "$sortie" $?
        total=$(echo "$sortie" | jq -r '.items | length')
        [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun nœud rendu par l'API"; exit $UNKNOWN; }
        sans_reseau=$(echo "$sortie" | jq -r '[.items[] | select([.status.conditions[]? | select(.type == "NetworkUnavailable" and .status == "True")] | length > 0)
            | .metadata.name + "(" + ([.status.conditions[] | select(.type == "NetworkUnavailable") | .reason] | first // "?") + ")"] | join(" ")')
        nombre=$(echo "$sans_reseau" | wc -w)
        perfdata="'noeuds_sans_reseau'=${nombre};;1;0 'noeuds'=${total};;;0"
        if [[ "$nombre" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} nœud(s) sans réseau de pods : $(echo "$sans_reseau" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        fi
        echo "OK - ${libelle} : réseau disponible sur les ${total} nœud(s) | ${perfdata}"
        exit $OK
        ;;

    calico)
        sortie=$(lire_json tigerastatus) || abandonner "$sortie" $?
        total=$(echo "$sortie" | jq -r '.items | length')
        indisponibles=$(echo "$sortie" | jq -r '[.items[] | select(([.status.conditions[]? | select(.type == "Available") | .status] | first // "Unknown") != "True") | .metadata.name] | join(" ")')
        degrades=$(echo "$sortie" | jq -r '[.items[] | select([.status.conditions[]? | select(.type == "Degraded" and .status == "True")] | length > 0)
            | .metadata.name + "(" + ([.status.conditions[] | select(.type == "Degraded") | .reason] | first // "?") + ")"] | join(" ")')
        nb_indisponibles=$(echo "$indisponibles" | wc -w)
        nb_degrades=$(echo "$degrades" | wc -w)
        perfdata="'composants_indisponibles'=${nb_indisponibles};;1;0 'composants_degrades'=${nb_degrades};1;;0 'composants'=${total};;;0"
        if [[ "$nb_indisponibles" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : composant(s) Calico indisponible(s) : $(echo "$indisponibles $degrades" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nb_degrades" -gt 0 ]]; then
            echo "WARNING - ${libelle} : composant(s) Calico dégradé(s) : $(echo "$degrades" | cut -c1-150) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} composant(s) Calico disponibles | ${perfdata}"
        exit $OK
        ;;

    ipam)
        plages=$(lire_json ippools.crd.projectcalico.org) || abandonner "$plages" $?
        blocs=$(lire_json ipamblocks.crd.projectcalico.org) || abandonner "$blocs" $?
        pods=$(lire_json pods --all-namespaces --field-selector=status.phase!=Succeeded,status.phase!=Failed) || abandonner "$pods" $?

        # Capacité : somme des plages actives ; attribuées : cases occupées des blocs
        capacite=$(echo "$plages" | jq -r '[.items[] | select(.spec.disabled != true) | .spec.cidr
            | select(test(":") | not) | split("/")[1] | tonumber | pow(2; 32 - .)] | add // 0')
        # Une ligne par nœud : adresses attribuées dans ses blocs, pods hors hostNetwork qui y tournent
        lignes=$(printf '%s\n%s\n' "$blocs" "$pods" | jq -rs --arg sep "$SEP" '
            .[0] as $blocs | .[1] as $pods
            | ($pods.items | map(select(.spec.hostNetwork != true and .spec.nodeName != null)) | group_by(.spec.nodeName)
               | map({key: .[0].spec.nodeName, value: length}) | from_entries) as $par_noeud
            | $blocs.items | map({noeud: ((.spec.affinity // "") | sub("^host:"; "")), attribuees: ([.spec.allocations[]? | select(. != null)] | length)})
            | group_by(.noeud)[] | {noeud: .[0].noeud, attribuees: (map(.attribuees) | add)}
            | [.noeud, .attribuees, ($par_noeud[.noeud] // 0)] | map(tostring) | join($sep)')
        [[ "${capacite:-0}" -eq 0 || -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucune plage IPv4 Calico active"; exit $UNKNOWN; }

        attribuees=0; fuites=0; detail_fuites=""
        while IFS="$SEP" read -r noeud nombre pods_noeud; do
            [[ -z "$noeud" ]] && continue
            attribuees=$((attribuees + nombre))
            # Une adresse par pod, plus l'adresse tunnel du nœud (IPIP/VXLAN)
            ecart=$(( nombre - pods_noeud - 1 ))
            if [[ "$ecart" -gt 2 ]]; then
                fuites=$((fuites + ecart)); detail_fuites+="${noeud}:${nombre}_pour_${pods_noeud}_pods "
            fi
        done <<< "$lignes"

        taux=$(awk -v a="$attribuees" -v c="$capacite" 'BEGIN{ printf "%.1f", a * 100 / c }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'adresses_attribuees'=${attribuees};;;0;${capacite} 'adresses_sans_pod'=${fuites};;;0"
        complement=""
        [[ -n "$detail_fuites" ]] && complement=" / adresses sans pod, à libérer par calicoctl ipam check : $(echo "$detail_fuites" | cut -c1-100)"
        detail="${attribuees}/${capacite} adresses de pods attribuées (${taux}%)${complement}"
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${detail} | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (noeuds, calico, ipam)"
        exit $UNKNOWN
        ;;
esac
