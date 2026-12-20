#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_pods.sh
# Description : Traque les pods en souffrance dans un cluster Kubernetes :
#               CrashLoopBackOff, redémarrages récents, conteneurs tués faute de
#               mémoire (OOMKilled), pods bloqués en Pending et conteneurs jamais prêts
# Date        : 2026-08-06
# Version     : 1.2
# Usage       : ./check_k8s_pods.sh -m <echecs|redemarrages|oom|attente> [-n <namespace>]
#               [-A] [-k <kubeconfig>] [-C <contexte>] [-E <regex_exclusion>]
#               [-F <minutes>] [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="echecs"
namespace=""
tous_namespaces=0
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=""
seuil_critical=""
libelle="Pods Kubernetes"
fenetre=60
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        echecs       pods en CrashLoopBackOff, Error ou ImagePullBackOff (défaut)
        redemarrages pods dont un conteneur a redémarré dans la fenêtre (-F)
        oom          pods dont un conteneur a été tué faute de mémoire dans la
                     fenêtre (-F) : limite mémoire trop basse ou fuite
        attente      pods bloqués en Pending ou dont les conteneurs ne sont pas prêts
  -n  Namespace ciblé (défaut : tous)
  -A  Tous les namespaces (défaut)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les pods dont le nom correspond à cette regex
  -F  Fenêtre des modes redemarrages et oom, en minutes (défaut 60)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq.
AIDE
}

while getopts "m:n:k:C:E:F:w:c:l:t:Ah" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
        A) tous_namespaces=1 ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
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
# kubectl refuse --all-namespaces avant la sous-commande : la portée suit le type d'objet
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get pods "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# Un pod terminé volontairement (Succeeded) n'est pas une anomalie, ni les pods
# refusés ou arrêtés par l'arrêt en douceur d'un nœud : leur contrôleur les a recréés
# ailleurs et ils restent listés jusqu'au ménage
# restartCount est cumulé depuis la création du pod : seul l'horodatage du dernier
# arrêt dit si le conteneur redémarre maintenant ou a redémarré il y a des semaines.
# TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en heure d'été
lignes=$(echo "$sortie" | TZ=UTC jq -r --arg exclusion "$exclusion" --argjson fenetre "$fenetre" '
    .items[]
    | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
    | select(.status.phase != "Succeeded")
    | select((.status.phase == "Failed" and (.status.reason // "" | test("^(NodeShutdown|Terminated)$"))) | not)
    | [ (.metadata.namespace + "/" + .metadata.name),
        (.status.phase // "Unknown"),
        ([.status.containerStatuses[]? | .restartCount] | add // 0),
        ([.status.containerStatuses[]? | select(.ready != true)] | length),
        ([.status.containerStatuses[]? | .lastState.terminated.finishedAt // empty
          | select(fromdateiso8601 >= (now - $fenetre * 60))] | length),
        ([.status.containerStatuses[]? | (.lastState.terminated, .state.terminated) | select(. != null)
          | select(.reason == "OOMKilled" and ((.finishedAt // "1970-01-01T00:00:00Z") | fromdateiso8601) >= (now - $fenetre * 60))
          | .] | length),
        ([.status.containerStatuses[]? | .state.waiting.reason // empty] | join(",")) ]
    | @tsv')

[[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun pod à surveiller | 'pods'=0;;;0"; exit $OK; }

total=0; en_echec=""; redemarrages_max=0; en_attente=""; redemarres=""; tues=""
while IFS=$'\t' read -r nom phase redemarrages non_prets recents oom raison; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    if echo "$raison" | grep -qE 'CrashLoopBackOff|ImagePullBackOff|ErrImagePull|CreateContainerError|InvalidImageName'; then
        en_echec+="${nom}(${raison}) "
    elif [[ "$phase" == "Failed" ]]; then
        en_echec+="${nom}(Failed) "
    fi
    [[ "${redemarrages:-0}" -gt "$redemarrages_max" ]] && redemarrages_max="$redemarrages"
    [[ "${recents:-0}" -gt 0 ]] && redemarres+="${nom}(${redemarrages}) "
    [[ "${oom:-0}" -gt 0 ]] && tues+="${nom} "
    if [[ "$phase" == "Pending" ]] || [[ "${non_prets:-0}" -gt 0 && "$phase" == "Running" ]]; then
        en_attente+="${nom}(${phase}) "
    fi
done <<< "$lignes"

case "$mode" in
    echecs)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        nombre=$(echo "$en_echec" | wc -w)
        perfdata="'pods_en_echec'=${nombre};${seuil_warning};${seuil_critical};0 'pods'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} pod(s) en échec : $(echo "$en_echec" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} pod(s) en échec : $(echo "$en_echec" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} pod(s), aucun en échec | ${perfdata}"
        exit $OK
        ;;
    redemarrages)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        nombre=$(echo "$redemarres" | wc -w)
        perfdata="'pods_redemarres'=${nombre};${seuil_warning};${seuil_critical};0 'redemarrages_max'=${redemarrages_max};;;0 'pods'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} pod(s) redémarré(s) depuis ${fenetre} min : $(echo "$redemarres" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} pod(s) redémarré(s) depuis ${fenetre} min : $(echo "$redemarres" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucun redémarrage depuis ${fenetre} min sur ${total} pod(s) | ${perfdata}"
        exit $OK
        ;;
    oom)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        nombre=$(echo "$tues" | wc -w)
        perfdata="'pods_oom'=${nombre};${seuil_warning};${seuil_critical};0 'pods'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} pod(s) tué(s) faute de mémoire depuis ${fenetre} min : $(echo "$tues" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} pod(s) tué(s) faute de mémoire depuis ${fenetre} min : $(echo "$tues" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : aucun OOMKilled depuis ${fenetre} min sur ${total} pod(s) | ${perfdata}"
        exit $OK
        ;;
    attente)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        nombre=$(echo "$en_attente" | wc -w)
        perfdata="'pods_en_attente'=${nombre};${seuil_warning};${seuil_critical};0 'pods'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} pod(s) non prêts : $(echo "$en_attente" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} pod(s) non prêts : $(echo "$en_attente" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} pod(s), tous prêts | ${perfdata}"
        exit $OK
        ;;
    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (echecs, redemarrages, oom, attente)"
        exit $UNKNOWN
        ;;
esac
