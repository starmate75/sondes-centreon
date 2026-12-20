#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_evenements.sh
# Description : Remonte les événements Warning graves d'un cluster Kubernetes
#               survenus récemment (placement impossible, montage de volume,
#               éviction, réseau, mémoire du nœud…), regroupés par raison, que
#               l'état des objets ne montre pas toujours
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_evenements.sh [-n <namespace>] [-k <kubeconfig>]
#               [-C <contexte>] [-R <regex_raisons>] [-E <regex_exclusion>]
#               [-F <minutes>] [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# BackOff, Unhealthy (sondes de pods), FailedDaemonPod et les redémarrages sont déjà couverts par
# check_k8s_pods et check_k8s_deploiements : seules les raisons sans autre signal sont retenues par défaut
readonly RAISONS_DEFAUT='^(FailedScheduling|FailedMount|FailedAttachVolume|FailedCreatePodSandBox|FailedCreate|Evicted|EvictionThresholdMet|SystemOOM|OOMKilling|FreeDiskSpaceFailed|ImageGCFailed|ProvisioningFailed|VolumeFailedDelete|NetworkNotReady|FailedKillPod|ContainerGCFailed|InvalidDiskCapacity)$'
# Raisons qui concernent un pod en attente de démarrage : résolues dès que le pod tourne
readonly RAISONS_PASSAGERES='^(FailedScheduling|FailedMount|FailedAttachVolume|FailedCreatePodSandBox|NetworkNotReady)$'

namespace=""
kubeconfig=""
contexte=""
raisons="$RAISONS_DEFAUT"
exclusion=""
fenetre=15
seuil_warning=1
seuil_critical=5
libelle="Événements Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -n  Namespace ciblé (défaut : tous)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -R  Regex des raisons retenues (défaut : placement, volumes, éviction,
      réseau, mémoire et disque des nœuds ; '.' pour toutes)
  -E  Exclure les objets dont le nom correspond à cette regex
  -F  Fenêtre en minutes : dernière occurrence de l'événement (défaut 15)
  -w  Seuil warning en nombre d'objets concernés (défaut 1)
  -c  Seuil critical (défaut 5)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Les événements ne vivent qu'une heure dans l'API (--event-ttl) : la fenêtre
doit rester sous cette durée.
Prérequis : kubectl et jq.
AIDE
}

while getopts "n:k:C:R:E:F:w:c:l:t:h" opt; do
    case $opt in
        n) namespace="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        R) raisons="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        F) fenetre="$OPTARG" ;;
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
[[ "$fenetre" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Fenêtre invalide (-F) : ${fenetre}"; exit $UNKNOWN; }

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

# Lit une ressource en JSON ou sort en CRITICAL si le cluster ne répond pas
lire_json() {
    local sortie code
    sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$@" "${portee[@]}" -o json 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; return 1; }
    if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"; return 1
    fi
    echo "$sortie"
}

sortie=$(lire_json events --field-selector type=Warning) || { echo "$sortie"; exit $CRITICAL; }
pods=$(lire_json pods) || { echo "$pods"; exit $CRITICAL; }

# Dernière occurrence : series (événements agrégés), lastTimestamp ou eventTime selon
# le composant émetteur ; les fractions de seconde gênent fromdateiso8601.
# Une ligne par raison : raison, nombre d'objets distincts, occurrences, exemples.
# Un pod placé et prêt depuis rend caducs ses événements de démarrage (un redémarrage
# du cluster en produit des dizaines) : ils ne comptent que si le pod souffre encore.
# Les deux documents passent par stdin : en argument, ils dépasseraient 128 Kio.
# TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en heure d'été
lignes=$(printf '%s\n%s\n' "$sortie" "$pods" | TZ=UTC jq -rs --arg raisons "$raisons" --arg exclusion "$exclusion" \
         --arg passageres "$RAISONS_PASSAGERES" --argjson fenetre "$fenetre" --arg sep "$SEP" '
    def instant: if . == null then null else sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601 end;
    (.[1].items | map(select(.status.phase == "Pending"
                             or (.status.phase == "Running" and ([.status.containerStatuses[]? | select(.ready != true)] | length > 0)))
                      | {key: (.metadata.namespace + "/" + .metadata.name), value: true}) | from_entries) as $souffrants
    | [.[0].items[]
     | select(.reason // "" | test($raisons))
     | select((.involvedObject.kind == "Pod" and (.reason | test($passageres))
               and ($souffrants[(.involvedObject.namespace // "") + "/" + (.involvedObject.name // "")] | not)) | not)
     | select($exclusion == "" or ((.involvedObject.name // "" | test($exclusion)) | not))
     | select(((.series.lastObservedTime // .lastTimestamp // .eventTime // .firstTimestamp) | instant) as $t
              | $t != null and $t >= (now - $fenetre * 60))
     | {raison: .reason,
        objet: ((.involvedObject.kind // "?") + "/" + (.involvedObject.namespace // "") + "/" + (.involvedObject.name // "?")),
        nombre: (.series.count // .count // 1)}]
    | group_by(.raison)
    | map({raison: .[0].raison, objets: (map(.objet) | unique), occurrences: (map(.nombre) | add)})
    | sort_by(-(.objets | length))[]
    | [.raison, (.objets | length), .occurrences, (.objets[0:2] | map(split("/") | .[1:] | join("/")) | join(","))]
    | map(tostring) | join($sep)')

total_objets=0; total_occurrences=0; detail=""
while IFS="$SEP" read -r raison objets occurrences exemples; do
    [[ -z "$raison" ]] && continue
    total_objets=$((total_objets + objets))
    total_occurrences=$((total_occurrences + occurrences))
    detail+="${raison}=${objets}(${exemples}) "
done <<< "$lignes"

perfdata="'objets_concernes'=${total_objets};${seuil_warning};${seuil_critical};0 'occurrences'=${total_occurrences};;;0"
if [[ "$total_objets" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${total_objets} objet(s) en anomalie depuis ${fenetre} min : $(echo "$detail" | cut -c1-180)| ${perfdata}"; exit $CRITICAL
elif [[ "$total_objets" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${total_objets} objet(s) en anomalie depuis ${fenetre} min : $(echo "$detail" | cut -c1-180)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : aucun événement grave depuis ${fenetre} min | ${perfdata}"
exit $OK
