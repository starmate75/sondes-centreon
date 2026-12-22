#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_buckets_publics.sh
# Description : Recherche les espaces de stockage objet exposés publiquement et
#               ceux dont le chiffrement au repos est absent. Une exposition
#               publique involontaire est la fuite de données la plus courante
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_buckets_publics.sh -F <aws|gcp> [-m <public|chiffrement>]
#               [-f <regex>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

famille=""
mode="public"
filtre=""
seuil_warning=1
seuil_critical=1
libelle="Stockage objet"
delai=40

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -F <fournisseur> [options]

  -F  Fournisseur : aws ou gcp (obligatoire)
  -m  Mode :
        public      espaces accessibles publiquement (défaut)
        chiffrement espaces sans chiffrement au repos déclaré
  -f  Ne considérer que les espaces dont le nom correspond à cette regex
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 1)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 40)

Sonde en lecture seule : elle ne modifie aucune autorisation.
AIDE
}

while getopts "F:m:f:w:c:l:t:h" opt; do
    case $opt in
        F) famille="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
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

exposes=""
illisibles=""
sans_chiffrement=""
total=0

case "$famille" in
    aws)
        command -v aws >/dev/null 2>&1 || { echo "UNKNOWN - aws CLI introuvable"; exit $UNKNOWN; }
        liste=$(timeout "$delai" aws s3api list-buckets --query 'Buckets[].Name' --output json 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 ]] || ! echo "$liste" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : accès refusé ou API indisponible ($(echo "$liste" | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi

        while IFS= read -r bucket; do
            [[ -z "$bucket" ]] && continue
            [[ -n "$filtre" && ! "$bucket" =~ $filtre ]] && continue
            total=$((total + 1))
            (( SECONDS > 45 )) && { illisibles+="${bucket} "; continue; }

            if [[ "$mode" == "public" ]]; then
                # Le blocage d'accès public est la protection de référence chez AWS
                blocage=$(timeout 10 aws s3api get-public-access-block --bucket "$bucket" --output json 2>&1)
                if [[ $? -ne 0 ]]; then
                    if grep -q 'NoSuchPublicAccessBlockConfiguration' <<< "$blocage"; then
                        exposes+="${bucket}(sans-blocage) "
                    else
                        illisibles+="${bucket} "
                    fi
                    continue
                fi
                tout_bloque=$(echo "$blocage" | jq -r '[.PublicAccessBlockConfiguration | .BlockPublicAcls, .IgnorePublicAcls, .BlockPublicPolicy, .RestrictPublicBuckets] | all')
                [[ "$tout_bloque" != "true" ]] && exposes+="${bucket}(blocage-partiel) "
            else
                chiffrement=$(timeout 10 aws s3api get-bucket-encryption --bucket "$bucket" --output json 2>&1)
                if [[ $? -ne 0 ]]; then
                    if grep -q 'ServerSideEncryptionConfigurationNotFoundError' <<< "$chiffrement"; then
                        sans_chiffrement+="${bucket} "
                    else
                        illisibles+="${bucket} "
                    fi
                fi
            fi
        done <<< "$(echo "$liste" | jq -r '.[]?')"
        ;;

    gcp)
        command -v gcloud >/dev/null 2>&1 || { echo "UNKNOWN - gcloud introuvable"; exit $UNKNOWN; }
        liste=$(timeout "$delai" gcloud storage buckets list --format=json --quiet 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if [[ $code -ne 0 ]] || ! echo "$liste" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : accès refusé ou API indisponible ($(echo "$liste" | head -1 | cut -c1-140))"
            exit $CRITICAL
        fi

        total=$(echo "$liste" | jq -r --arg f "$filtre" '[.[] | select($f == "" or (.name | test($f)))] | length')
        if [[ "$mode" == "public" ]]; then
            # publicAccessPrevention à « enforced » interdit toute exposition
            exposes=$(echo "$liste" | jq -r --arg f "$filtre" '
                [.[] | select($f == "" or (.name | test($f)))
                     | select((.iamConfiguration.publicAccessPrevention // "inherited") != "enforced")
                     | .name] | join(" ")')
        else
            sans_chiffrement=$(echo "$liste" | jq -r --arg f "$filtre" '
                [.[] | select($f == "" or (.name | test($f)))
                     | select((.encryption.defaultKmsKeyName // "") == "")
                     | .name] | join(" ")')
        fi
        ;;

    *)
        echo "UNKNOWN - Fournisseur inconnu : ${famille} (aws, gcp)"
        exit $UNKNOWN
        ;;
esac

[[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun espace de stockage ne correspond"; exit $UNKNOWN; }

if [[ "$mode" == "public" ]]; then
    nombre=$(echo "$exposes" | wc -w)
    sujet="espace(s) sans protection contre l'accès public"
    metrique="buckets_exposes"
    detail="$exposes"
else
    nombre=$(echo "$sans_chiffrement" | wc -w)
    sujet="espace(s) sans chiffrement au repos déclaré"
    metrique="buckets_sans_chiffrement"
    detail="$sans_chiffrement"
fi

perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0 'buckets'=${total};;;0"

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${total} ${sujet} — $(echo "$detail" | cut -c1-150)| ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${total} ${sujet} — $(echo "$detail" | cut -c1-150)| ${perfdata}"
    exit $WARNING
fi
if [[ -n "$illisibles" ]]; then
    echo "UNKNOWN - ${libelle} : configuration illisible pour $(echo "$illisibles" | wc -w)/${total} espace(s) : $(echo "$illisibles" | cut -c1-120)| ${perfdata}"
    exit $UNKNOWN
fi
echo "OK - ${libelle} : ${total} espace(s), aucun ${sujet} | ${perfdata}"
exit $OK
