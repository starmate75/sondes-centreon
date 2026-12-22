#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_longhorn.sh
# Description : Surveille le stockage répliqué Longhorn d'un cluster Kubernetes :
#               volumes dégradés ou en panne, nœuds et disques de stockage
#               indisponibles, espace disque et capacité planifiable
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_k8s_longhorn.sh -m <volumes|noeuds|espace|planification>
#               [-n <namespace>] [-k <kubeconfig>] [-C <contexte>]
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

mode="volumes"
namespace="longhorn-system"
kubeconfig=""
contexte=""
seuil_warning=""
seuil_critical=""
libelle="Longhorn"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        volumes       volumes faulted (CRITICAL), degraded ou attachés sans
                      état connu (WARNING) (défaut)
        noeuds        nœuds Longhorn non prêts ou non planifiables, disques
                      en défaut
        espace        occupation du disque Longhorn le plus plein, en % ;
                      seuils par défaut tirés du réglage
                      storage-minimal-available-percentage : au-delà, Longhorn
                      refuse d'y placer de nouvelles répliques
        planification capacité réservée par les répliques, en % de la capacité
                      planifiable (réservé et sur-allocation déduits)
  -n  Namespace de Longhorn (défaut longhorn-system)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -w  Seuil warning (espace : seuil critical - 10 ; planification : 80)
  -c  Seuil critical (espace : 100 - storage-minimal-available-percentage ;
      planification : 95)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq, droit de lecture sur les ressources longhorn.io.
AIDE
}

while getopts "m:n:k:C:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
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

# Lit une ressource Longhorn en JSON ou sort proprement si le cluster ne répond pas
lire_json() {
    local sortie code
    sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$@" -n "$namespace" -o json 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; return 1; }
    if echo "$sortie" | grep -q "the server doesn't have a resource type"; then
        echo "UNKNOWN - ${libelle} : Longhorn n'est pas installé sur ce cluster"; return 2
    fi
    if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"; return 1
    fi
    echo "$sortie"
}

# Sort en erreur selon le code renvoyé par lire_json
abandonner() {
    echo "$1"
    [[ "$2" -eq 2 ]] && exit $UNKNOWN
    exit $CRITICAL
}

# Compare une valeur décimale aux seuils (alerte quand elle MONTE)
conclure() {
    local valeur="$1" detail="$2" perfdata="$3"
    if awk -v v="$valeur" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
        echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
    elif awk -v v="$valeur" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
        echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${detail} | ${perfdata}"
    exit $OK
}

case "$mode" in
    volumes)
        sortie=$(lire_json volumes.longhorn.io) || abandonner "$sortie" $?
        lignes=$(echo "$sortie" | jq -r --arg sep "$SEP" '.items[]
            | [ .metadata.name,
                ((.status.kubernetesStatus.namespace // "") + "/" + (.status.kubernetesStatus.pvcName // "")),
                (.status.state // "unknown"),
                (.status.robustness // "unknown") ]
            | join($sep)')
        [[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun volume | 'volumes'=0;;;0"; exit $OK; }

        total=0; en_panne=""; degrades=""; detaches=0
        while IFS="$SEP" read -r nom pvc etat robustesse; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            [[ "$pvc" == "/" ]] && pvc="$nom"
            case "$robustesse" in
                faulted)  en_panne+="${pvc} " ;;
                degraded) degrades+="${pvc} " ;;
                healthy)  ;;
                # Un volume détaché n'a pas de robustesse calculée : c'est normal
                *) if [[ "$etat" == "detached" ]]; then detaches=$((detaches + 1))
                   else degrades+="${pvc}(${etat}) "; fi ;;
            esac
        done <<< "$lignes"

        nb_panne=$(echo "$en_panne" | wc -w)
        nb_degrades=$(echo "$degrades" | wc -w)
        perfdata="'volumes_en_panne'=${nb_panne};;1;0 'volumes_degrades'=${nb_degrades};1;;0 'volumes_detaches'=${detaches};;;0 'volumes'=${total};;;0"
        # faulted : plus aucune réplique saine, les données ne sont plus servies
        if [[ "$nb_panne" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nb_panne}/${total} volume(s) en panne : $(echo "${en_panne}${degrades}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nb_degrades" -gt 0 ]]; then
            echo "WARNING - ${libelle} : ${nb_degrades}/${total} volume(s) dégradé(s), une réplique manque : $(echo "$degrades" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} volume(s), tous répliqués (${detaches} détaché(s)) | ${perfdata}"
        exit $OK
        ;;

    noeuds)
        sortie=$(lire_json nodes.longhorn.io) || abandonner "$sortie" $?
        # RequiredPackages et KernelModulesLoaded ne concernent que le moteur v2 :
        # seules Ready et Schedulable conditionnent le placement des répliques
        lignes=$(echo "$sortie" | jq -r --arg sep "$SEP" '.items[]
            | [ .metadata.name,
                ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "Unknown"),
                ([.status.conditions[]? | select(.type == "Schedulable") | .status] | first // "Unknown"),
                (if .spec.allowScheduling == false then "false" else "true" end),
                ([.status.diskStatus // {} | to_entries[]
                  | select([.value.conditions[]? | select(.status != "True")] | length > 0) | .key] | join(",")) ]
            | join($sep)')
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun nœud Longhorn"; exit $UNKNOWN; }

        total=0; non_prets=""; non_planifiables=""; isoles=""; disques=""
        while IFS="$SEP" read -r nom pret planifiable autorise disques_ko; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            [[ "$pret" != "True" ]] && non_prets+="${nom} "
            [[ "$autorise" == "false" ]] && isoles+="${nom} "
            [[ "$pret" == "True" && "$planifiable" != "True" ]] && non_planifiables+="${nom} "
            [[ -n "$disques_ko" ]] && disques+="${nom}(${disques_ko}) "
        done <<< "$lignes"

        nb_non_prets=$(echo "$non_prets" | wc -w)
        nb_autres=$(echo "${non_planifiables}${isoles}${disques}" | wc -w)
        perfdata="'noeuds_non_prets'=${nb_non_prets};;1;0 'noeuds_restreints'=${nb_autres};1;;0 'noeuds'=${total};;;0"
        if [[ "$nb_non_prets" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nb_non_prets}/${total} nœud(s) de stockage non prêts : ${non_prets}| ${perfdata}"; exit $CRITICAL
        elif [[ "$nb_autres" -gt 0 ]]; then
            detail=""
            [[ -n "$non_planifiables" ]] && detail+="non planifiables : $(echo "$non_planifiables" | cut -c1-60)/ "
            [[ -n "$isoles" ]] && detail+="planification désactivée : $(echo "$isoles" | cut -c1-60)/ "
            [[ -n "$disques" ]] && detail+="disques en défaut : $(echo "$disques" | cut -c1-60)"
            echo "WARNING - ${libelle} : ${detail% / }| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} nœud(s) de stockage prêts et planifiables | ${perfdata}"
        exit $OK
        ;;

    espace|planification)
        sortie=$(lire_json nodes.longhorn.io) || abandonner "$sortie" $?
        reglages=$(lire_json settings.longhorn.io) || abandonner "$reglages" $?
        minimum=$(echo "$reglages" | jq -r '[.items[] | select(.metadata.name == "storage-minimal-available-percentage") | .value] | first // "25"')
        surallocation=$(echo "$reglages" | jq -r '[.items[] | select(.metadata.name == "storage-over-provisioning-percentage") | .value] | first // "100"')

        # Une ligne par disque : nœud/disque, maximum, disponible, réservé, planifié
        disques=$(echo "$sortie" | jq -r --arg sep "$SEP" '.items[] | .metadata.name as $noeud | .spec.disks as $config
            | .status.diskStatus // {} | to_entries[]
            | [ ($noeud + "/" + .key), (.value.storageMaximum // 0), (.value.storageAvailable // 0),
                ($config[.key].storageReserved // 0), (.value.storageScheduled // 0) ]
            | map(tostring) | join($sep)')
        [[ -z "$disques" ]] && { echo "UNKNOWN - ${libelle} : aucun disque Longhorn"; exit $UNKNOWN; }

        if [[ "$mode" == "espace" ]]; then
            [[ -z "$seuil_critical" ]] && seuil_critical=$(( 100 - minimum ))
            [[ -z "$seuil_warning"  ]] && seuil_warning=$(( seuil_critical - 10 ))
            pire=$(echo "$disques" | awk -F"$SEP" '$2 > 0 { o = ($2 - $3) * 100 / $2; if (n == 0 || o > m) { m = o; d = $1; l = $3 } n++ }
                END { if (n) printf "%.1f%s%s%s%.1f%s%d", m, FS, d, FS, l / 1073741824, FS, n }')
            [[ -z "$pire" ]] && { echo "UNKNOWN - ${libelle} : capacité des disques illisible"; exit $UNKNOWN; }
            IFS="$SEP" read -r taux disque libre_go nombre <<< "$pire"
            perfdata="'occupation_max'=${taux}%;${seuil_warning};${seuil_critical};0;100 'disques'=${nombre};;;0"
            conclure "$taux" "disque ${disque} plein à ${taux}% (${libre_go} Go libres), sur ${nombre} disque(s)" "$perfdata"
        else
            [[ -z "$seuil_warning"  ]] && seuil_warning=80
            [[ -z "$seuil_critical" ]] && seuil_critical=95
            # Longhorn n'alloue au plus que (maximum - réservé) x sur-allocation
            pire=$(echo "$disques" | awk -F"$SEP" -v s="$surallocation" '{ c = ($2 - $4) * s / 100; if (c <= 0) next
                    p = $5 * 100 / c; if (n == 0 || p > m) { m = p; d = $1 } n++ }
                END { if (n) printf "%.1f%s%s%s%d", m, FS, d, FS, n }')
            [[ -z "$pire" ]] && { echo "UNKNOWN - ${libelle} : capacité des disques illisible"; exit $UNKNOWN; }
            IFS="$SEP" read -r taux disque nombre <<< "$pire"
            perfdata="'planification_max'=${taux}%;${seuil_warning};${seuil_critical};0;100 'disques'=${nombre};;;0"
            conclure "$taux" "disque ${disque} planifié à ${taux}% (sur-allocation ${surallocation}%), sur ${nombre} disque(s)" "$perfdata"
        fi
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (volumes, noeuds, espace, planification)"
        exit $UNKNOWN
        ;;
esac
