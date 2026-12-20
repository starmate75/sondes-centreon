#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_velero.sh
# Description : Surveille les sauvegardes Velero d'un cluster Kubernetes :
#               fraîcheur et résultat de la dernière sauvegarde de chaque
#               planification, disponibilité des emplacements de stockage
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_velero.sh -m <sauvegardes|emplacements> [-n <namespace>]
#               [-k <kubeconfig>] [-C <contexte>] [-E <regex_exclusion>]
#               [-w <heures>] [-c <heures>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

mode="sauvegardes"
namespace="velero"
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=26
seuil_critical=50
libelle="Velero"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        sauvegardes  pour chaque planification active : âge de la dernière
                     sauvegarde réussie et résultat de la dernière terminée
                     (Failed ou PartiallyFailed) (défaut)
        emplacements emplacements de stockage (BackupStorageLocation)
                     indisponibles : plus aucune sauvegarde ne peut y être écrite
  -n  Namespace de Velero (défaut velero)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les planifications dont le nom correspond à cette regex
  -w  Âge warning de la dernière sauvegarde réussie, en heures (défaut 26)
  -c  Âge critical, en heures (défaut 50)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Les seuils par défaut conviennent à une planification quotidienne.
Prérequis : kubectl et jq, droit de lecture sur les ressources velero.io.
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

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get schedules.velero.io,backups.velero.io,backupstoragelocations.velero.io \
         -n "$namespace" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -q "the server doesn't have a resource type"; then
    echo "UNKNOWN - ${libelle} : Velero n'est pas installé sur ce cluster"
    exit $UNKNOWN
fi
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

case "$mode" in
    sauvegardes)
        # Une ligne par planification : nom, heures depuis la dernière réussite (-1 si
        # aucune), phase de la dernière sauvegarde terminée.
        # TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en heure d'été
        lignes=$(echo "$sortie" | TZ=UTC jq -r --arg exclusion "$exclusion" --arg sep "$SEP" '
            [.items[] | select(.kind == "Backup")] as $sauvegardes
            | .items[] | select(.kind == "Schedule")
            | select(.spec.paused != true)
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | .metadata.name as $nom
            | [$sauvegardes[] | select(.metadata.labels["velero.io/schedule-name"] == $nom)] as $miennes
            | ([$miennes[] | select(.status.phase == "Completed") | .status.completionTimestamp // empty] | max) as $reussie
            | ([$miennes[] | select(.status.phase // "" | test("^(Completed|Failed|PartiallyFailed|FailedValidation)$"))]
               | sort_by(.status.startTimestamp // .metadata.creationTimestamp) | last) as $derniere
            | [ $nom,
                (if $reussie then ((now - ($reussie | fromdateiso8601)) / 3600 | floor) else -1 end),
                ($derniere.status.phase // "-"),
                ($derniere.metadata.name // "-") ]
            | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucune planification active"; exit $UNKNOWN; }

        total=0; critiques=""; avertissements=""; echecs=""; age_max=0
        while IFS="$SEP" read -r nom heures phase derniere; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            # Le dernier échec est cité même quand l'âge suffit à alerter : il en donne la cause
            [[ "$phase" != "Completed" && "$phase" != "-" ]] && echecs+="${derniere}(${phase}) "
            if [[ "$heures" -lt 0 ]]; then
                critiques+="${nom}(aucune_reussite) "; continue
            fi
            [[ "$heures" -gt "$age_max" ]] && age_max="$heures"
            if [[ "$heures" -ge "$seuil_critical" ]]; then
                critiques+="${nom}(${heures}h) "
            elif [[ "$heures" -ge "$seuil_warning" ]]; then
                avertissements+="${nom}(${heures}h) "
            fi
        done <<< "$lignes"

        nb_echecs=$(echo "$echecs" | wc -w)
        perfdata="'age_max'=${age_max}h;${seuil_warning};${seuil_critical};0 'sauvegardes_en_echec'=${nb_echecs};;;0 'planifications'=${total};;;0"
        detail_echecs=""
        [[ -n "$echecs" ]] && detail_echecs="/ dernier échec : $(echo "$echecs" | cut -c1-100)"
        if [[ -n "$critiques" ]]; then
            echo "CRITICAL - ${libelle} : dernière réussite trop ancienne ou absente : $(echo "$critiques" | cut -c1-100)${detail_echecs}| ${perfdata}"; exit $CRITICAL
        elif [[ -n "$avertissements" ]]; then
            echo "WARNING - ${libelle} : dernière réussite trop ancienne : $(echo "$avertissements" | cut -c1-100)${detail_echecs}| ${perfdata}"; exit $WARNING
        elif [[ -n "$echecs" ]]; then
            # Échec récent mais réussite encore dans les seuils : la prochaine exécution peut rattraper
            echo "WARNING - ${libelle} : dernière sauvegarde en échec : $(echo "$echecs" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} planification(s), dernière réussite il y a ${age_max} h au plus | ${perfdata}"
        exit $OK
        ;;

    emplacements)
        lignes=$(echo "$sortie" | jq -r --arg sep "$SEP" '.items[] | select(.kind == "BackupStorageLocation")
            | [.metadata.name, (.status.phase // "Unknown"), (.spec.default // false | tostring)] | join($sep)')
        [[ -z "$lignes" ]] && { echo "CRITICAL - ${libelle} : aucun emplacement de stockage déclaré"; exit $CRITICAL; }

        total=0; indisponibles=""
        while IFS="$SEP" read -r nom phase defaut; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            [[ "$phase" != "Available" ]] && indisponibles+="${nom}(${phase}) "
        done <<< "$lignes"

        nombre=$(echo "$indisponibles" | wc -w)
        perfdata="'emplacements_indisponibles'=${nombre};;1;0 'emplacements'=${total};;;0"
        if [[ "$nombre" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} emplacement(s) de stockage indisponible(s) : $(echo "$indisponibles" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${total} emplacement(s) de stockage disponible(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sauvegardes, emplacements)"
        exit $UNKNOWN
        ;;
esac
