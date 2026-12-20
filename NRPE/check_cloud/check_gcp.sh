#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_gcp.sh
# Description : Surveille des ressources Google Cloud via le CLI gcloud :
#               instances Compute Engine arrêtées ou en erreur, disques non
#               rattachés et instantanés vieillissants
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_gcp.sh -m <instances|disques|instantanes|quotas>
#               [-p <projet>] [-z <zone>] [-f <regex>] [-j <jours>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="instances"
projet=""
zone=""
filtre=""
jours=30
seuil_warning=""
seuil_critical=""
libelle="GCP"
delai=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        instances   instances Compute Engine hors état RUNNING (défaut)
        disques     disques persistants non rattachés, qui restent facturés
        instantanes instantanés plus vieux que -j jours
        quotas      quotas régionaux proches de leur limite
  -p  Projet GCP (sinon celui de la configuration active)
  -z  Zone ou région à cibler
  -f  Ne considérer que les ressources dont le nom correspond à cette regex
  -j  Ancienneté en jours (mode instantanes, défaut 30)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 60)

Prérequis : gcloud authentifié (compte de service en lecture seule recommandé).
AIDE
}

while getopts "m:p:z:f:j:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        p) projet="$OPTARG" ;;
        z) zone="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v gcloud >/dev/null 2>&1 || { echo "UNKNOWN - gcloud introuvable"; exit $UNKNOWN; }
command -v jq     >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

arguments=(--format=json --quiet)
[[ -n "$projet" ]] && arguments+=(--project "$projet")

executer() {
    timeout "$delai" gcloud "$@" "${arguments[@]}" 2>&1
}

verifier() {
    local sortie="$1" code="$2"
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if echo "$sortie" | grep -qiE 'ERROR:|credentials|not authenticated|permission denied'; then
        echo "CRITICAL - ${libelle} : $(echo "$sortie" | grep -iE 'ERROR:|credentials|permission' | head -1 | cut -c1-140)"
        exit $CRITICAL
    fi
    if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "UNKNOWN - ${libelle} : réponse gcloud illisible"
        exit $UNKNOWN
    fi
}

case "$mode" in
    instances)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        commande=(compute instances list)
        [[ -n "$zone" ]] && commande+=(--zones "$zone")
        sortie=$(executer "${commande[@]}"); verifier "$sortie" $?

        total=$(echo "$sortie" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f)))] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune instance ne correspond"; exit $UNKNOWN; }
        arretees=$(echo "$sortie" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f))) | select(.status != "RUNNING")] | length')
        noms=$(echo "$sortie" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f))) | select(.status != "RUNNING") | .name + "(" + .status + ")"] | join(" ")' | cut -c1-150)
        perfdata="'instances_arretees'=${arretees};${seuil_warning};${seuil_critical};0 'instances'=${total};;;0"

        # Une instance arrêtée continue de facturer son disque et garde son IP interne
        if [[ "$arretees" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${arretees}/${total} instance(s) hors service — ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$arretees" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${arretees}/${total} instance(s) hors service — ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} instance(s), toutes en fonctionnement | ${perfdata}"
        exit $OK
        ;;

    disques)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=5
        sortie=$(executer compute disks list); verifier "$sortie" $?

        total=$(echo "$sortie" | jq -r '[.[]] | length')
        orphelins=$(echo "$sortie" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f))) | select((.users // []) | length == 0)] | length')
        volume=$(echo "$sortie" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f))) | select((.users // []) | length == 0) | (.sizeGb | tonumber)] | add // 0')
        noms=$(echo "$sortie" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f))) | select((.users // []) | length == 0) | .name] | join(" ")' | cut -c1-150)
        perfdata="'disques_orphelins'=${orphelins};${seuil_warning};${seuil_critical};0 'disques'=${total};;;0 'volume_orphelin'=${volume}GB;;;0"

        if [[ "$orphelins" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${orphelins} disque(s) non rattaché(s), ${volume} Go facturés — ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$orphelins" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${orphelins} disque(s) non rattaché(s), ${volume} Go facturés — ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} disque(s), aucun orphelin | ${perfdata}"
        exit $OK
        ;;

    instantanes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=5
        [[ -z "$seuil_critical" ]] && seuil_critical=20
        sortie=$(executer compute snapshots list); verifier "$sortie" $?

        limite=$(date -d "${jours} days ago" +%s)
        resultat=$(echo "$sortie" | jq -r --arg f "$filtre" '.[] | select($f == "" or (.name | test($f))) | [.name, .creationTimestamp] | @tsv')
        total=0; anciens=0; noms=""
        while IFS=$'\t' read -r nom creation; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            horodatage=$(date -d "$creation" +%s 2>/dev/null)
            [[ -z "$horodatage" ]] && continue
            if [[ "$horodatage" -lt "$limite" ]]; then
                anciens=$((anciens + 1)); noms+="${nom} "
            fi
        done <<< "$resultat"

        perfdata="'instantanes_anciens'=${anciens};${seuil_warning};${seuil_critical};0 'instantanes'=${total};;;0"
        if [[ "$anciens" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${anciens} instantané(s) de plus de ${jours} jours — $(echo "$noms" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
        elif [[ "$anciens" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${anciens} instantané(s) de plus de ${jours} jours — $(echo "$noms" | cut -c1-140)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} instantané(s), ${anciens} de plus de ${jours} jours | ${perfdata}"
        exit $OK
        ;;

    quotas)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        commande=(compute regions describe "${zone:-europe-west1}")
        sortie=$(executer "${commande[@]}"); verifier "$sortie" $?

        pire=$(echo "$sortie" | jq -r '[.quotas[]? | select(.limit > 0) | {nom: .metric, taux: (.usage * 100 / .limit)}] | sort_by(.taux) | last // empty')
        [[ -z "$pire" ]] && { echo "UNKNOWN - ${libelle} : aucun quota exploitable"; exit $UNKNOWN; }
        nom_quota=$(echo "$pire" | jq -r '.nom')
        taux=$(echo "$pire" | jq -r '.taux' | awk '{ printf "%.1f", $1 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : quota ${nom_quota} à ${taux}% | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : quota ${nom_quota} à ${taux}% | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : quota le plus consommé ${nom_quota} à ${taux}% | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (instances, disques, instantanes, quotas)"
        exit $UNKNOWN
        ;;
esac
