#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_quotas_cloud.sh
# Description : Surveille les quotas de service des fournisseurs cloud avant
#               qu'ils ne bloquent un déploiement : quota le plus consommé de la
#               région et quota nommé en particulier
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_quotas_cloud.sh -F <aws|gcp> [-r <region>] [-q <quota>]
#               [-p <projet>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

famille=""
region=""
quota=""
projet=""
seuil_warning=80
seuil_critical=90
libelle="Quotas cloud"
delai=25

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -F <fournisseur> [options]

  -F  Fournisseur : aws ou gcp (obligatoire)
  -r  Région à interroger (défaut : europe-west1 pour GCP, région du profil pour AWS)
  -q  Quota précis à surveiller (sinon le plus consommé de la région)
  -p  Projet GCP
  -w  Seuil warning en pourcentage (défaut 80)
  -c  Seuil critical (défaut 90)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 25 par appel)

Un quota atteint fait échouer les déploiements sans prévenir : c'est une panne
qui ne se voit pas dans la supervision classique.
AIDE
}

while getopts "F:r:q:p:w:c:l:t:h" opt; do
    case $opt in
        F) famille="$OPTARG" ;;
        r) region="$OPTARG" ;;
        q) quota="$OPTARG" ;;
        p) projet="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$famille" ]] && { echo "UNKNOWN - Fournisseur manquant (-F)"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

case "$famille" in
    gcp)
        command -v gcloud >/dev/null 2>&1 || { echo "UNKNOWN - gcloud introuvable"; exit $UNKNOWN; }
        [[ -z "$region" ]] && region="europe-west1"
        arguments=(compute regions describe "$region" --format=json --quiet)
        [[ -n "$projet" ]] && arguments+=(--project "$projet")

        sortie=$(timeout "$delai" gcloud "${arguments[@]}" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : gcloud en échec ($(echo "$sortie" | grep -iE 'ERROR' | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi

        if [[ -n "$quota" ]]; then
            ligne=$(echo "$sortie" | jq -r --arg q "$quota" '[.quotas[]? | select(.metric == $q)] | first // empty')
            [[ -z "$ligne" ]] && { echo "UNKNOWN - ${libelle} : quota ${quota} introuvable dans ${region}"; exit $UNKNOWN; }
        else
            ligne=$(echo "$sortie" | jq -r '[.quotas[]? | select(.limit > 0)] | map({metric, usage, limit, taux: (.usage * 100 / .limit)}) | sort_by(.taux) | last // empty')
            [[ -z "$ligne" ]] && { echo "UNKNOWN - ${libelle} : aucun quota exploitable"; exit $UNKNOWN; }
        fi
        nom=$(echo "$ligne" | jq -r '.metric')
        utilise=$(echo "$ligne" | jq -r '.usage')
        limite=$(echo "$ligne" | jq -r '.limit')
        ;;

    aws)
        command -v aws >/dev/null 2>&1 || { echo "UNKNOWN - aws CLI introuvable"; exit $UNKNOWN; }
        arguments=(--output json)
        [[ -n "$region" ]] && arguments+=(--region "$region")

        # Service Quotas publie les limites, mais pas la consommation :
        # on la mesure sur le service concerné, ici les instances EC2
        if [[ -z "$quota" ]]; then
            quota="L-1216C47A"
        fi
        limite_json=$(timeout "$delai" aws service-quotas get-service-quota \
            --service-code ec2 --quota-code "$quota" "${arguments[@]}" 2>&1)
        code=$?
        if [[ $code -ne 0 ]] || ! echo "$limite_json" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : Service Quotas inaccessible ($(echo "$limite_json" | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi
        nom=$(echo "$limite_json" | jq -r '.Quota.QuotaName // "quota"')
        limite=$(echo "$limite_json" | jq -r '.Quota.Value // 0')

        instances=$(timeout "$delai" aws ec2 describe-instances \
            --filters Name=instance-state-name,Values=running "${arguments[@]}" 2>&1)
        if [[ $? -ne 0 ]] || ! echo "$instances" | jq -e '.Reservations' >/dev/null 2>&1; then
            echo "UNKNOWN - ${libelle} : liste des instances EC2 illisible ($(echo "$instances" | grep -m1 . | cut -c1-140))"
            exit $UNKNOWN
        fi
        vcpu=$(echo "$instances" | jq -r '[.Reservations[]?.Instances[]?.CpuOptions | (.CoreCount * .ThreadsPerCore)] | add // 0')
        utilise="${vcpu:-0}"
        ;;

    *)
        echo "UNKNOWN - Fournisseur inconnu : ${famille} (aws, gcp)"
        exit $UNKNOWN
        ;;
esac

[[ -z "$limite" || "$limite" == "0" ]] && { echo "UNKNOWN - ${libelle} : limite du quota ${nom} illisible"; exit $UNKNOWN; }
taux=$(awk -v u="${utilise:-0}" -v l="$limite" 'BEGIN{ printf "%.1f", u*100/l }')
perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'utilise'=${utilise};;;0;${limite} 'limite'=${limite};;;0"

if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${nom} à ${taux}% (${utilise}/${limite}) | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${nom} à ${taux}% (${utilise}/${limite}) | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${nom} à ${taux}% (${utilise}/${limite}) | ${perfdata}"
exit $OK
