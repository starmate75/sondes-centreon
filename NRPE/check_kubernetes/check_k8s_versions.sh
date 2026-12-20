#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_versions.sh
# Description : Surveille les versions d'un cluster Kubernetes : écart entre
#               composants du control plane et kubelets (politique de version),
#               fin de support de la version en service, et API dépréciées
#               encore appelées qui casseront à la prochaine mise à jour
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_versions.sh -m <ecart|support|depreciees>
#               [-k <kubeconfig>] [-C <contexte>] [-V <derniere_version>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
readonly URL_STABLE="https://dl.k8s.io/release/stable.txt"
# Le projet maintient les trois dernières versions mineures
readonly MINEURES_MAINTENUES=3
# Un kubelet peut avoir jusqu'à trois versions mineures de retard sur l'apiserver, jamais d'avance
readonly RETARD_KUBELET_MAX=3

mode="ecart"
kubeconfig=""
contexte=""
derniere=""
libelle="Versions Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        ecart      composants du control plane de versions différentes
                   (mise à jour inachevée) et kubelets en retard (WARNING),
                   kubelet en avance sur l'apiserver ou trop en retard (CRITICAL) (défaut)
        support    version en service comparée à la dernière publiée : avant-dernière
                   version maintenue (WARNING), version plus maintenue (CRITICAL)
        depreciees API dépréciées appelées depuis le démarrage de l'apiserver
                   et dont le retrait est annoncé (CRITICAL si le retrait
                   tombe à la prochaine version mineure)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -V  Dernière version publiée, ex. v1.37.1 (mode support, défaut : lue sur
      ${URL_STABLE}, accès Internet requis)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Le mode depreciees lit /metrics de l'apiserver qui répond : en haute
disponibilité, chaque apiserver ne compte que les appels qu'il a servis.
Prérequis : kubectl et jq.
AIDE
}

while getopts "m:k:C:V:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        V) derniere="$OPTARG" ;;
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

# Version mineure d'une chaîne v1.37.1 (ou 1.37.1-0)
mineure() {
    echo "$1" | sed -nE 's/^v?[0-9]+\.([0-9]+).*/\1/p'
}

serveur=$(timeout "$delai" kubectl "${arguments[@]}" version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // empty' 2>/dev/null)
[[ -z "$serveur" ]] && { echo "CRITICAL - ${libelle} : cluster injoignable"; exit $CRITICAL; }
mineure_serveur=$(mineure "$serveur")

case "$mode" in
    ecart)
        noeuds=$(timeout "$delai" kubectl "${arguments[@]}" get nodes -o json 2>/dev/null)
        echo "$noeuds" | jq -e . >/dev/null 2>&1 || { echo "CRITICAL - ${libelle} : liste des nœuds illisible"; exit $CRITICAL; }
        # Pods statiques de kubeadm ; un cluster managé (EKS, GKE…) n'en a pas
        plan=$(timeout "$delai" kubectl "${arguments[@]}" get pods -n kube-system -l tier=control-plane -o json 2>/dev/null \
               | jq -r --arg sep "$SEP" '.items[]? | select(.metadata.labels.component != "etcd")
                   | [.metadata.labels.component, .spec.nodeName, (.spec.containers[0].image | split(":") | last)] | join($sep)' 2>/dev/null)

        critiques=""; avertissements=""
        versions_plan=$(echo "$plan" | awk -F"$SEP" 'NF { print $3 }' | sort -u | tr '\n' ' ')
        if [[ $(echo "$versions_plan" | wc -w) -gt 1 ]]; then
            avertissements+="control_plane_mixte(${versions_plan% }) "
        fi

        lignes=$(echo "$noeuds" | jq -r --arg sep "$SEP" '.items[] | [.metadata.name, .status.nodeInfo.kubeletVersion] | join($sep)')
        total=0; retard_max=0
        while IFS="$SEP" read -r nom version; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            m=$(mineure "$version")
            [[ -z "$m" ]] && continue
            retard=$(( mineure_serveur - m ))
            [[ "$retard" -gt "$retard_max" ]] && retard_max="$retard"
            if [[ "$retard" -lt 0 ]]; then
                critiques+="${nom}(${version}_en_avance) "
            elif [[ "$retard" -gt "$RETARD_KUBELET_MAX" ]]; then
                critiques+="${nom}(${version}) "
            elif [[ "$version" != "$serveur" ]]; then
                avertissements+="${nom}(${version}) "
            fi
        done <<< "$lignes"

        perfdata="'retard_kubelet_max'=${retard_max};1;$((RETARD_KUBELET_MAX + 1));0 'noeuds'=${total};;;0"
        if [[ -n "$critiques" ]]; then
            echo "CRITICAL - ${libelle} : apiserver ${serveur}, kubelet(s) hors politique de version : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ -n "$avertissements" ]]; then
            echo "WARNING - ${libelle} : apiserver ${serveur}, mise à jour inachevée : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${serveur} partout (control plane et ${total} kubelet(s)) | ${perfdata}"
        exit $OK
        ;;

    support)
        if [[ -z "$derniere" ]]; then
            derniere=$(curl -fsS -m "$delai" "$URL_STABLE" 2>/dev/null)
            [[ -z "$derniere" ]] && { echo "UNKNOWN - ${libelle} : dernière version introuvable (${URL_STABLE} injoignable, passer -V)"; exit $UNKNOWN; }
        fi
        mineure_derniere=$(mineure "$derniere")
        [[ -z "$mineure_derniere" ]] && { echo "UNKNOWN - ${libelle} : version illisible (${derniere})"; exit $UNKNOWN; }
        retard=$(( mineure_derniere - mineure_serveur ))
        [[ "$retard" -lt 0 ]] && retard=0
        perfdata="'retard_mineur'=${retard};$((MINEURES_MAINTENUES - 1));${MINEURES_MAINTENUES};0"
        if [[ "$retard" -ge "$MINEURES_MAINTENUES" ]]; then
            echo "CRITICAL - ${libelle} : ${serveur} n'est plus maintenue (dernière ${derniere}, ${retard} versions mineures de retard) | ${perfdata}"; exit $CRITICAL
        elif [[ "$retard" -eq $((MINEURES_MAINTENUES - 1)) ]]; then
            echo "WARNING - ${libelle} : ${serveur} est la plus ancienne version maintenue (dernière ${derniere}) : planifier la mise à jour | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${serveur}, maintenue (dernière ${derniere}) | ${perfdata}"
        exit $OK
        ;;

    depreciees)
        metriques=$(timeout "$delai" kubectl "${arguments[@]}" get --raw /metrics 2>&1)
        code=$?
        if [[ $code -ne 0 ]]; then
            echo "UNKNOWN - ${libelle} : /metrics illisible ($(echo "$metriques" | head -1 | cut -c1-100))"; exit $UNKNOWN
        fi
        # Une série par API dépréciée appelée ; removed_release vide = dépréciée sans date de retrait
        lignes=$(echo "$metriques" | grep -E '^apiserver_requested_deprecated_apis\{' \
                 | sed -nE 's/.*group="([^"]*)".*removed_release="([^"]+)".*resource="([^"]*)".*version="([^"]*)".*/\1\t\2\t\3\t\4/p')
        critiques=""; avertissements=""; nombre=0
        while IFS=$'\t' read -r groupe retrait ressource version; do
            [[ -z "$retrait" ]] && continue
            nombre=$((nombre + 1))
            api="${ressource}.${groupe:-core}/${version}(retrait_${retrait})"
            if [[ "$(mineure "$retrait")" -le $((mineure_serveur + 1)) ]]; then critiques+="${api} "
            else avertissements+="${api} "; fi
        done <<< "$lignes"

        perfdata="'api_depreciees'=${nombre};1;;0"
        if [[ -n "$critiques" ]]; then
            echo "CRITICAL - ${libelle} : API retirée(s) à la prochaine version mineure encore appelée(s) : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ -n "$avertissements" ]]; then
            echo "WARNING - ${libelle} : API dépréciée(s) encore appelée(s) : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucune API en voie de retrait appelée depuis le démarrage de l'apiserver | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (ecart, support, depreciees)"
        exit $UNKNOWN
        ;;
esac
