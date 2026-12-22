#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_reseau.sh
# Description : Surveille l'exposition réseau d'un cluster Kubernetes : services
#               LoadBalancer sans adresse externe, épuisement des plages MetalLB,
#               passerelles et routes de la Gateway API refusées ou non programmées
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_k8s_reseau.sh -m <loadbalancer|adresses|passerelles>
#               [-n <namespace>] [-k <kubeconfig>] [-C <contexte>]
#               [-E <regex_exclusion>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# awk formaterait les décimales avec une virgule sous une locale française
export LC_ALL=C

mode="loadbalancer"
namespace=""
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=""
seuil_critical=""
libelle="Réseau Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        loadbalancer services LoadBalancer sans adresse externe attribuée :
                     injoignables depuis l'extérieur du cluster (défaut)
        adresses     occupation de la plage MetalLB la plus remplie, en %
        passerelles  Gateway non acceptées ou non programmées (CRITICAL),
                     écouteurs et HTTPRoute refusés ou aux références
                     non résolues (WARNING)
  -n  Namespace ciblé (loadbalancer et passerelles, défaut : tous)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les objets dont le nom correspond à cette regex
  -w  Seuil warning (loadbalancer : services, défaut 1 ; adresses : %, défaut 80)
  -c  Seuil critical (loadbalancer : défaut 1 ; adresses : défaut 95)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq.
AIDE
}

while getopts "m:n:k:C:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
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

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

# Lit des ressources en JSON ; code 2 si leur type n'existe pas sur le cluster
lire_json() {
    local sortie code
    sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$@" -o json 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; return 1; }
    if echo "$sortie" | grep -q "the server doesn't have a resource type"; then
        echo "UNKNOWN - ${libelle} : $(echo "$sortie" | grep -o '"[^"]*"' | head -1) absent de ce cluster"; return 2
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
    loadbalancer)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        sortie=$(lire_json services "${portee[@]}") || abandonner "$sortie" $?
        total=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '[.items[] | select(.spec.type == "LoadBalancer")
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))] | length')
        sans_adresse=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '[.items[] | select(.spec.type == "LoadBalancer")
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | select(([.status.loadBalancer.ingress[]? | .ip // .hostname] | length) == 0)
            | .metadata.namespace + "/" + .metadata.name] | join(" ")')
        nombre=$(echo "$sans_adresse" | wc -w)
        perfdata="'services_sans_adresse'=${nombre};${seuil_warning};${seuil_critical};0 'services_loadbalancer'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} service(s) LoadBalancer sans adresse externe : $(echo "$sans_adresse" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} service(s) LoadBalancer sans adresse externe : $(echo "$sans_adresse" | cut -c1-150) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} service(s) LoadBalancer, tous adressés | ${perfdata}"
        exit $OK
        ;;

    adresses)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=95
        sortie=$(lire_json ipaddresspools.metallb.io --all-namespaces) || abandonner "$sortie" $?
        lignes=$(echo "$sortie" | jq -r --arg sep "$SEP" '.items[]
            | [ .metadata.name,
                ((.status.assignedIPv4 // 0) + (.status.assignedIPv6 // 0)),
                ((.status.availableIPv4 // 0) + (.status.availableIPv6 // 0)) ]
            | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucune plage MetalLB"; exit $UNKNOWN; }
        # Les versions de MetalLB antérieures à 0.15 ne publient pas ces compteurs
        pire=$(echo "$lignes" | awk -F"$SEP" '($2 + $3) > 0 { t = $2 * 100 / ($2 + $3); if (n == 0 || t > m) { m = t; p = $1; a = $2; l = $3 } n++ }
            END { if (n) printf "%.1f%s%s%s%d%s%d%s%d", m, FS, p, FS, a, FS, l, FS, n }')
        [[ -z "$pire" ]] && { echo "UNKNOWN - ${libelle} : compteurs d'adresses absents (MetalLB trop ancien ?)"; exit $UNKNOWN; }
        IFS="$SEP" read -r taux plage attribuees libres nombre <<< "$pire"
        perfdata="'occupation_max'=${taux}%;${seuil_warning};${seuil_critical};0;100 'adresses_attribuees'=${attribuees};;;0 'adresses_libres'=${libres};;;0"
        detail="plage ${plage} occupée à ${taux}% (${attribuees} attribuée(s), ${libres} libre(s)), sur ${nombre} plage(s)"
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${detail} | ${perfdata}"
        exit $OK
        ;;

    passerelles)
        passerelles=$(lire_json gateways.gateway.networking.k8s.io "${portee[@]}") || abandonner "$passerelles" $?
        routes=$(lire_json httproutes.gateway.networking.k8s.io "${portee[@]}") || abandonner "$routes" $?

        en_defaut=$(echo "$passerelles" | jq -r --arg exclusion "$exclusion" '[.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | select([.status.conditions[]? | select(.type == "Accepted" or .type == "Programmed") | select(.status == "True")] | length < 2)
            | .metadata.namespace + "/" + .metadata.name] | join(" ")')
        ecouteurs=$(echo "$passerelles" | jq -r --arg exclusion "$exclusion" '[.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | (.metadata.namespace + "/" + .metadata.name) as $passerelle
            | .status.listeners[]? | select([.conditions[]? | select(.status != "True" and .type != "Conflicted")] | length > 0)
            | $passerelle + ":" + .name] | join(" ")')
        # Une route est rattachée à une ou plusieurs passerelles : chacune donne son verdict
        refusees=$(echo "$routes" | jq -r --arg exclusion "$exclusion" '[.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | select(((.status.parents // []) | length == 0)
                     or ([.status.parents[].conditions[]? | select(.type == "Accepted" or .type == "ResolvedRefs") | select(.status != "True")] | length > 0))
            | .metadata.namespace + "/" + .metadata.name] | join(" ")')
        nb_passerelles=$(echo "$passerelles" | jq -r '.items | length')
        nb_routes=$(echo "$routes" | jq -r '.items | length')
        nb_defaut=$(echo "$en_defaut" | wc -w)
        nb_autres=$(echo "$ecouteurs $refusees" | wc -w)
        perfdata="'passerelles_en_defaut'=${nb_defaut};;1;0 'routes_ou_ecouteurs_en_defaut'=${nb_autres};1;;0 'passerelles'=${nb_passerelles};;;0 'routes'=${nb_routes};;;0"

        [[ "$nb_passerelles" -eq 0 ]] && { echo "OK - ${libelle} : aucune Gateway déclarée | ${perfdata}"; exit $OK; }
        if [[ "$nb_defaut" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nb_defaut}/${nb_passerelles} Gateway non programmée(s) : $(echo "$en_defaut" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nb_autres" -gt 0 ]]; then
            echo "WARNING - ${libelle} : écouteur(s) ou route(s) en défaut : $(echo "$ecouteurs $refusees" | sed 's/^ *//' | cut -c1-150) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nb_passerelles} Gateway et ${nb_routes} HTTPRoute acceptées | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (loadbalancer, adresses, passerelles)"
        exit $UNKNOWN
        ;;
esac
