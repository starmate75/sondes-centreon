#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_argocd.sh
# Description : Surveille les applications Argo CD d'un cluster Kubernetes :
#               santé des ressources déployées, écart avec le dépôt git et
#               synchronisations en échec
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_argocd.sh -m <sante|synchro|erreurs> [-n <namespace>]
#               [-k <kubeconfig>] [-C <contexte>] [-E <regex_exclusion>]
#               [-D <minutes>] [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Séparateur de champs : une tabulation fusionnerait les champs vides à la lecture
readonly SEP=$'\x1f'

mode="sante"
namespace=""
kubeconfig=""
contexte=""
exclusion=""
duree=10
seuil_warning=""
seuil_critical=""
libelle="Argo CD"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        sante   applications Degraded ou Missing (CRITICAL), Unknown ou
                Progressing depuis plus de -D minutes (WARNING) (défaut)
        synchro applications OutOfSync : le cluster s'écarte du dépôt git
        erreurs dernière synchronisation en échec ou condition d'erreur
                (dépôt injoignable, manifeste invalide…) : l'application peut
                rester Healthy sur l'ancienne version
  -n  Namespace des applications (défaut : tous)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les applications dont le nom correspond à cette regex
  -D  Durée tolérée en Progressing, en minutes (mode sante, défaut 10)
  -w  Seuil warning en nombre d'applications (synchro et erreurs, défaut 1)
  -c  Seuil critical (synchro et erreurs, défaut 3)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq, droit de lecture sur applications.argoproj.io.
AIDE
}

while getopts "m:n:k:C:E:D:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        D) duree="$OPTARG" ;;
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
[[ "$duree" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Durée invalide (-D) : ${duree}"; exit $UNKNOWN; }
[[ -z "$seuil_warning"  ]] && seuil_warning=1
[[ -z "$seuil_critical" ]] && seuil_critical=3

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get applications.argoproj.io "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -q "the server doesn't have a resource type"; then
    echo "UNKNOWN - ${libelle} : Argo CD n'est pas installé sur ce cluster"
    exit $UNKNOWN
fi
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en heure d'été
lignes=$(echo "$sortie" | TZ=UTC jq -r --arg exclusion "$exclusion" --arg sep "$SEP" '
    .items[]
    | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
    | [ .metadata.name,
        (.status.health.status // "Unknown"),
        (((now - (.status.health.lastTransitionTime // empty | fromdateiso8601)) / 60 | floor) // 0),
        (.status.sync.status // "Unknown"),
        (.status.operationState.phase // "-"),
        ([.status.conditions[]? | select(.type | test("Error$")) | .type] | join(",")) ]
    | map(tostring) | join($sep)')

[[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucune application trouvée"; exit $UNKNOWN; }

total=0; critiques=""; avertissements=""; desynchronisees=""; en_erreur=""
while IFS="$SEP" read -r nom sante minutes synchro operation conditions; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    case "$sante" in
        Degraded|Missing) critiques+="${nom}(${sante}) " ;;
        Unknown)          avertissements+="${nom}(Unknown) " ;;
        # Une synchronisation en cours passe par Progressing : seule la durée est anormale
        Progressing)      [[ "${minutes:-0}" -ge "$duree" ]] && avertissements+="${nom}(Progressing_${minutes}min) " ;;
    esac
    [[ "$synchro" != "Synced" ]] && desynchronisees+="${nom}(${synchro}) "
    if [[ "$operation" == "Failed" || "$operation" == "Error" ]]; then
        en_erreur+="${nom}(synchro_${operation}) "
    elif [[ -n "$conditions" ]]; then
        en_erreur+="${nom}(${conditions}) "
    fi
done <<< "$lignes"

case "$mode" in
    sante)
        nb_critiques=$(echo "$critiques" | wc -w)
        nb_avertissements=$(echo "$avertissements" | wc -w)
        perfdata="'applications_degradees'=${nb_critiques};;1;0 'applications_incertaines'=${nb_avertissements};1;;0 'applications'=${total};;;0"
        if [[ "$nb_critiques" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nb_critiques}/${total} application(s) en défaut : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nb_avertissements" -gt 0 ]]; then
            echo "WARNING - ${libelle} : ${nb_avertissements}/${total} application(s) à surveiller : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} application(s) en bonne santé | ${perfdata}"
        exit $OK
        ;;
    synchro|erreurs)
        if [[ "$mode" == "synchro" ]]; then
            liste="$desynchronisees"; metrique="applications_desynchronisees"; sujet="désynchronisée(s) du dépôt git"; bilan="toutes synchronisées"
        else
            liste="$en_erreur"; metrique="applications_en_erreur"; sujet="en erreur de synchronisation"; bilan="aucune erreur de synchronisation"
        fi
        nombre=$(echo "$liste" | wc -w)
        perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0 'applications'=${total};;;0"
        if [[ "$nombre" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} application(s) ${sujet} : $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre}/${total} application(s) ${sujet} : $(echo "$liste" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} application(s), ${bilan} | ${perfdata}"
        exit $OK
        ;;
    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, synchro, erreurs)"
        exit $UNKNOWN
        ;;
esac
