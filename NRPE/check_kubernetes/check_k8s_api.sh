#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_api.sh
# Description : Surveille l'API d'un cluster Kubernetes : contrôles internes
#               de /readyz (etcd compris), disponibilité de chaque kube-apiserver
#               derrière l'adresse virtuelle, API agrégées et temps de réponse
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_api.sh -m <sante|controle|agregees|latence>
#               [-k <kubeconfig>] [-C <contexte>] [-N <nb_attendu>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="sante"
kubeconfig=""
contexte=""
attendus=""
seuil_warning=""
seuil_critical=""
libelle="API Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        sante    contrôles internes de /readyz en échec, etcd compris (défaut)
        controle chaque kube-apiserver interrogé directement, sans passer par
                 l'adresse virtuelle : un control plane tombé reste invisible
                 tant qu'un autre répond derrière elle
        agregees API agrégées indisponibles (metrics.k8s.io…) : HPA, kubectl top
                 et suppression de namespaces en dépendent
        latence  temps de réponse de l'API, en millisecondes
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -N  Nombre de kube-apiserver attendus (mode controle, défaut : nombre de
      nœuds portant le rôle control-plane)
  -w  Seuil warning (controle : apiservers absents, défaut 1 ;
      agregees : API indisponibles, défaut 1 ; latence : ms, défaut 500)
  -c  Seuil critical (controle : défaut 2 ; agregees : défaut 1 ; latence : défaut 2000)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq, kubeconfig lisible par l'utilisateur qui exécute la sonde.
AIDE
}

while getopts "m:k:C:N:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        N) attendus="$OPTARG" ;;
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

# Lit une ressource en JSON ou sort en CRITICAL si le cluster ne répond pas
lire_json() {
    local sortie code
    sortie=$(timeout "$delai" kubectl "${arguments[@]}" "$@" -o json 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi
    echo "$sortie"
}

case "$mode" in
    sante)
        sortie=$(timeout "$delai" kubectl "${arguments[@]}" get --raw '/readyz?verbose' 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        # En échec, kubectl renvoie le corps de /readyz dans son message d'erreur
        echecs=$(echo "$sortie" | grep -oE '\[-\][^ ]+' | sed 's/^\[-\]//' | sort -u | tr '\n' ' ')
        reussis=$(echo "$sortie" | grep -cE '^\[\+\]')
        if [[ $code -ne 0 && -z "$echecs" ]]; then
            echo "CRITICAL - ${libelle} : injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi
        nombre=$(echo "$echecs" | wc -w)
        perfdata="'controles_en_echec'=${nombre};;1;0 'controles_reussis'=${reussis};;;0"
        if [[ "$nombre" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} contrôle(s) /readyz en échec : $(echo "$echecs" | cut -c1-150)| ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : prête, ${reussis} contrôle(s) /readyz réussis | ${perfdata}"
        exit $OK
        ;;

    controle)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=2
        noeuds=$(lire_json get nodes -l node-role.kubernetes.io/control-plane) || { echo "$noeuds"; exit $CRITICAL; }
        adresses=$(echo "$noeuds" | jq -r '.items[] | [.metadata.name, ([.status.addresses[] | select(.type == "InternalIP") | .address] | first // "")] | @tsv')
        [[ -z "$adresses" ]] && { echo "UNKNOWN - ${libelle} : aucun nœud control-plane trouvé (étiquette node-role.kubernetes.io/control-plane)"; exit $UNKNOWN; }

        # Port réel des apiservers, publié par le Service kubernetes du namespace default
        port=$(timeout "$delai" kubectl "${arguments[@]}" get endpointslices -n default \
               -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].ports[0].port}' 2>/dev/null)
        [[ "$port" =~ ^[0-9]+$ ]] || port=6443

        presents=0; absents=""
        while IFS=$'\t' read -r nom adresse; do
            [[ -z "$nom" ]] && continue
            if [[ -n "$adresse" ]] && [[ "$(timeout 10 kubectl "${arguments[@]}" --server "https://${adresse}:${port}" \
                    --request-timeout=8s get --raw /readyz 2>/dev/null)" == "ok" ]]; then
                presents=$((presents + 1))
            else
                absents+="${nom} "
            fi
        done <<< "$adresses"

        total=$(echo "$adresses" | grep -c .)
        [[ -n "$attendus" ]] && total="$attendus"
        manquants=$(( total - presents ))
        [[ "$manquants" -lt 0 ]] && manquants=0
        perfdata="'apiservers_prets'=${presents};;;0;${total} 'apiservers_absents'=${manquants};${seuil_warning};${seuil_critical};0"

        if [[ "$presents" -eq 0 || "$manquants" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${presents}/${total} kube-apiserver prêt(s), en défaut : ${absents:-?}| ${perfdata}"; exit $CRITICAL
        elif [[ "$manquants" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${presents}/${total} kube-apiserver prêt(s), en défaut : ${absents:-?}| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${presents}/${total} kube-apiserver prêts | ${perfdata}"
        exit $OK
        ;;

    agregees)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        sortie=$(lire_json get apiservices) || { echo "$sortie"; exit $CRITICAL; }
        # Les API locales (sans service) sont servies par l'apiserver lui-même
        total=$(echo "$sortie" | jq -r '[.items[] | select(.spec.service != null)] | length')
        indisponibles=$(echo "$sortie" | jq -r '[.items[] | select(.spec.service != null)
            | select(([.status.conditions[]? | select(.type == "Available") | .status] | first // "Unknown") != "True")
            | .metadata.name + "(" + ([.status.conditions[]? | select(.type == "Available") | .reason] | first // "?") + ")"] | join(" ")')
        nombre=$(echo "$indisponibles" | wc -w)
        perfdata="'api_indisponibles'=${nombre};${seuil_warning};${seuil_critical};0 'api_agregees'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} API agrégée(s) indisponible(s) : $(echo "$indisponibles" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} API agrégée(s) indisponible(s) : $(echo "$indisponibles" | cut -c1-150) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} API agrégée(s) disponible(s) | ${perfdata}"
        exit $OK
        ;;

    latence)
        [[ -z "$seuil_warning"  ]] && seuil_warning=500
        [[ -z "$seuil_critical" ]] && seuil_critical=2000
        # Une lecture réelle (passage par etcd), pas un simple /healthz servi de mémoire
        debut=$(date +%s%N)
        sortie=$(timeout "$delai" kubectl "${arguments[@]}" get --raw '/api/v1/namespaces/kube-system' 2>&1)
        code=$?
        fin=$(date +%s%N)
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }
        millisecondes=$(( (fin - debut) / 1000000 ))
        perfdata="'latence'=${millisecondes}ms;${seuil_warning};${seuil_critical};0"
        if [[ "$millisecondes" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${millisecondes} ms pour une lecture | ${perfdata}"; exit $CRITICAL
        elif [[ "$millisecondes" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${millisecondes} ms pour une lecture | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${millisecondes} ms pour une lecture | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, controle, agregees, latence)"
        exit $UNKNOWN
        ;;
esac
