#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_jobs.sh
# Description : Surveille les tâches planifiées d'un cluster Kubernetes : Jobs
#               en échec (dernière exécution de chaque CronJob) et CronJobs
#               sans exécution réussie depuis trop longtemps
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_jobs.sh -m <echecs|retard> [-n <namespace>]
#               [-k <kubeconfig>] [-C <contexte>] [-E <regex_exclusion>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

mode="echecs"
namespace=""
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=""
seuil_critical=""
libelle="Jobs Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        echecs Jobs en échec ; pour un CronJob, seule sa dernière exécution
               compte : un échec rattrapé par l'exécution suivante est ignoré (défaut)
        retard CronJobs actifs dont la dernière réussite est plus ancienne
               que les seuils (planification manquée, échecs répétés)
  -n  Namespace ciblé (défaut : tous)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les Jobs ou CronJobs dont le nom correspond à cette regex
  -w  Seuil warning (echecs : Jobs, défaut 1 ; retard : heures, défaut 26)
  -c  Seuil critical (echecs : défaut 3 ; retard : défaut 50)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Les seuils du mode retard conviennent à des CronJobs quotidiens : passer -E
ou une sonde dédiée par CronJob pour des fréquences différentes.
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

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get jobs,cronjobs "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

case "$mode" in
    echecs)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        # Regroupement par CronJob propriétaire (ou par Job isolé), puis dernier créé
        resultat=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '
            [.items[] | select(.kind == "Job")
             | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
             | .metadata.name as $nom
             | . + {groupe: (.metadata.namespace + "/" + ([.metadata.ownerReferences[]? | select(.kind == "CronJob") | .name] | first // $nom))}]
            | group_by(.groupe) | map(sort_by(.metadata.creationTimestamp) | last)
            | [length, ([.[] | select([.status.conditions[]? | select(.type == "Failed" and .status == "True")] | length > 0)
                         | .groupe + "(" + ([.status.conditions[]? | select(.type == "Failed") | .reason] | first // "Failed") + ")"] | join(" "))]
            | map(tostring) | join("\u001f")')
        IFS="$SEP" read -r total en_echec <<< "$resultat"
        nombre=$(echo "$en_echec" | wc -w)
        perfdata="'jobs_en_echec'=${nombre};${seuil_warning};${seuil_critical};0 'jobs'=${total:-0};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} Job(s) en échec : $(echo "$en_echec" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} Job(s) en échec : $(echo "$en_echec" | cut -c1-150) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total:-0} Job(s), dernière exécution réussie ou en cours | ${perfdata}"
        exit $OK
        ;;

    retard)
        [[ -z "$seuil_warning"  ]] && seuil_warning=26
        [[ -z "$seuil_critical" ]] && seuil_critical=50
        # Sans réussite connue, l'âge part de la création du CronJob : un CronJob
        # tout juste créé n'est pas en retard.
        # TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en heure d'été
        lignes=$(echo "$sortie" | TZ=UTC jq -r --arg exclusion "$exclusion" --arg sep "$SEP" '.items[]
            | select(.kind == "CronJob" and .spec.suspend != true)
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | [ (.metadata.namespace + "/" + .metadata.name),
                ((now - ((.status.lastSuccessfulTime // .metadata.creationTimestamp) | fromdateiso8601)) / 3600 | floor),
                (if .status.lastSuccessfulTime then "reussite" else "jamais" end) ]
            | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun CronJob actif | 'cronjobs'=0;;;0"; exit $OK; }

        total=0; critiques=""; avertissements=""; age_max=0
        while IFS="$SEP" read -r nom heures origine; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            [[ "$heures" -gt "$age_max" ]] && age_max="$heures"
            etiquette="${heures}h"
            [[ "$origine" == "jamais" ]] && etiquette="aucune_reussite_en_${heures}h"
            if [[ "$heures" -ge "$seuil_critical" ]]; then critiques+="${nom}(${etiquette}) "
            elif [[ "$heures" -ge "$seuil_warning" ]]; then avertissements+="${nom}(${etiquette}) "; fi
        done <<< "$lignes"

        perfdata="'age_max'=${age_max}h;${seuil_warning};${seuil_critical};0 'cronjobs'=${total};;;0"
        if [[ -n "$critiques" ]]; then
            echo "CRITICAL - ${libelle} : CronJob(s) sans réussite récente : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ -n "$avertissements" ]]; then
            echo "WARNING - ${libelle} : CronJob(s) sans réussite récente : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} CronJob(s), dernière réussite il y a ${age_max} h au plus | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (echecs, retard)"
        exit $UNKNOWN
        ;;
esac
