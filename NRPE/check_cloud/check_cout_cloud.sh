#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cout_cloud.sh
# Description : Surveille la dépense cloud du mois en cours et sa dérive :
#               montant engagé face au budget annoncé, et projection de fin de
#               mois au rythme constaté. Couvre AWS, Azure et GCP
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_cout_cloud.sh -F <aws|azure|gcp> -b <budget>
#               [-m <engage|projection>] [-p <projet_ou_abonnement>]
#               [-D <dataset_bigquery>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

famille=""
budget=""
mode="engage"
projet=""
dataset=""
seuil_warning=80
seuil_critical=100
libelle="Coût cloud"
delai=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -F <fournisseur> -b <budget> [options]

  -F  Fournisseur : aws, azure ou gcp (obligatoire)
  -b  Budget mensuel de référence, dans la devise du compte (obligatoire)
  -m  Mode :
        engage     dépense déjà engagée ce mois-ci (défaut)
        projection dépense projetée en fin de mois au rythme actuel
  -p  Projet GCP ou abonnement Azure
  -D  Table BigQuery d'export de facturation (GCP), ex: projet.dataset.table
  -w  Seuil warning en pourcentage du budget (défaut 80)
  -c  Seuil critical (défaut 100)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 60)

La facturation n'est pas temps réel : les fournisseurs consolident avec
plusieurs heures de retard, ce qui suffit largement pour un suivi de budget.
AIDE
}

while getopts "F:b:m:p:D:w:c:l:t:h" opt; do
    case $opt in
        F) famille="$OPTARG" ;;
        b) budget="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        p) projet="$OPTARG" ;;
        D) dataset="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$famille" ]] && { echo "UNKNOWN - Fournisseur manquant (-F)"; exit $UNKNOWN; }
[[ -z "$budget"  ]] && { echo "UNKNOWN - Budget manquant (-b)"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

debut_mois=$(date +%Y-%m-01)
demain=$(date -d tomorrow +%Y-%m-%d)
jour_courant=$(date +%d)
jours_du_mois=$(date -d "$(date +%Y-%m-01) +1 month -1 day" +%d)

case "$famille" in
    aws)
        command -v aws >/dev/null 2>&1 || { echo "UNKNOWN - aws CLI introuvable"; exit $UNKNOWN; }
        sortie=$(timeout "$delai" aws ce get-cost-and-usage \
            --time-period "Start=${debut_mois},End=${demain}" \
            --granularity MONTHLY --metrics UnblendedCost --output json 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : API de facturation inaccessible ($(echo "$sortie" | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi
        engage=$(echo "$sortie" | jq -r '[.ResultsByTime[]?.Total.UnblendedCost.Amount | tonumber] | add // 0')
        devise=$(echo "$sortie" | jq -r '.ResultsByTime[0].Total.UnblendedCost.Unit // "USD"')
        ;;

    azure)
        command -v az >/dev/null 2>&1 || { echo "UNKNOWN - az CLI introuvable"; exit $UNKNOWN; }
        arguments=(consumption usage list --start-date "$debut_mois" --end-date "$(date +%Y-%m-%d)" --output json)
        [[ -n "$projet" ]] && arguments+=(--subscription "$projet")
        sortie=$(timeout "$delai" az "${arguments[@]}" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : API de facturation inaccessible ($(echo "$sortie" | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi
        engage=$(echo "$sortie" | jq -r '[.[]? | (.pretaxCost | tonumber)] | add // 0')
        devise=$(echo "$sortie" | jq -r '.[0].currency // "EUR"')
        ;;

    gcp)
        command -v bq >/dev/null 2>&1 || { echo "UNKNOWN - bq introuvable : l'export de facturation BigQuery est requis"; exit $UNKNOWN; }
        [[ -z "$dataset" ]] && { echo "UNKNOWN - Table BigQuery de facturation manquante (-D)"; exit $UNKNOWN; }
        # GCP n'expose pas de coût courant par API : il faut passer par l'export BigQuery
        requete="SELECT SUM(cost) AS total, ANY_VALUE(currency) AS devise FROM \`${dataset}\`
                  WHERE DATE(usage_start_time) >= '${debut_mois}'"
        [[ -n "$projet" ]] && requete+=" AND project.id = '${projet}'"
        sortie=$(timeout "$delai" bq query --nouse_legacy_sql --format=json "$requete" 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : requête de facturation en échec ($(echo "$sortie" | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi
        engage=$(echo "$sortie" | jq -r '.[0].total // 0')
        devise=$(echo "$sortie" | jq -r '.[0].devise // "EUR"')
        ;;

    *)
        echo "UNKNOWN - Fournisseur inconnu : ${famille} (aws, azure, gcp)"
        exit $UNKNOWN
        ;;
esac

engage=$(awk -v v="${engage:-0}" 'BEGIN{ printf "%.2f", v }')

if [[ "$mode" == "projection" ]]; then
    # Projection linéaire : la dépense engagée ramenée au mois complet
    valeur=$(awk -v e="$engage" -v j="$jour_courant" -v m="$jours_du_mois" 'BEGIN{ printf "%.2f", (j > 0 ? e * m / j : e) }')
    etiquette="projection de fin de mois"
else
    valeur="$engage"
    etiquette="dépense engagée"
fi

taux=$(awk -v v="$valeur" -v b="$budget" 'BEGIN{ printf "%.1f", (b > 0 ? v*100/b : 0) }')
perfdata="'occupation_budget'=${taux}%;${seuil_warning};${seuil_critical};0 'montant'=${valeur};;;0 'budget'=${budget};;;0 'engage'=${engage};;;0"

if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${etiquette} de ${valeur} ${devise} pour un budget de ${budget} (${taux}%) | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${etiquette} de ${valeur} ${devise} pour un budget de ${budget} (${taux}%) | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${etiquette} de ${valeur} ${devise} pour un budget de ${budget} (${taux}%) | ${perfdata}"
exit $OK
