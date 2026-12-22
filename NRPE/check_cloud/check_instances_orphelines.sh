#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_instances_orphelines.sh
# Description : Recense les ressources cloud facturées sans être utilisées :
#               volumes détachés, adresses IP réservées non associées et
#               instantanés sans volume d'origine
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_instances_orphelines.sh -F <aws|azure> -m <volumes|adresses|instantanes>
#               [-r <region>] [-j <jours>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

famille=""
mode="volumes"
region=""
jours=90
seuil_warning=1
seuil_critical=10
libelle="Ressources orphelines"
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -F <fournisseur> [options]

  -F  Fournisseur : aws ou azure (obligatoire)
  -m  Mode :
        volumes     volumes de stockage détachés (défaut)
        adresses    adresses IP réservées non associées
        instantanes instantanés plus vieux que -j jours
  -r  Région à cibler
  -j  Ancienneté en jours (mode instantanes, défaut 90)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 10)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)

Ces ressources continuent d'être facturées alors qu'elles ne servent plus.
AIDE
}

while getopts "F:m:r:j:w:c:l:t:h" opt; do
    case $opt in
        F) famille="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        r) region="$OPTARG" ;;
        j) jours="$OPTARG" ;;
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
    aws)
        command -v aws >/dev/null 2>&1 || { echo "UNKNOWN - aws CLI introuvable"; exit $UNKNOWN; }
        arguments=(--output json)
        [[ -n "$region" ]] && arguments+=(--region "$region")

        case "$mode" in
            volumes)
                sortie=$(timeout "$delai" aws ec2 describe-volumes \
                    --filters Name=status,Values=available "${arguments[@]}" 2>&1)
                code=$?
                [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : API EC2 inaccessible ($(echo "$sortie" | head -1 | cut -c1-140))"; exit $CRITICAL; }
                nombre=$(echo "$sortie" | jq -r '.Volumes | length // 0')
                volume=$(echo "$sortie" | jq -r '[.Volumes[]?.Size] | add // 0')
                noms=$(echo "$sortie" | jq -r '[.Volumes[]?.VolumeId] | join(" ")' | cut -c1-150)
                sujet="volume(s) détaché(s), ${volume} Go facturés"
                metrique="volumes_detaches"
                ;;
            adresses)
                sortie=$(timeout "$delai" aws ec2 describe-addresses "${arguments[@]}" 2>&1)
                code=$?
                [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : API EC2 inaccessible"; exit $CRITICAL; }
                # Une adresse élastique non associée est facturée à l'heure
                nombre=$(echo "$sortie" | jq -r '[.Addresses[]? | select(.AssociationId == null)] | length')
                noms=$(echo "$sortie" | jq -r '[.Addresses[]? | select(.AssociationId == null) | .PublicIp] | join(" ")' | cut -c1-150)
                sujet="adresse(s) IP réservée(s) non associée(s)"
                metrique="adresses_inutilisees"
                ;;
            instantanes)
                sortie=$(timeout "$delai" aws ec2 describe-snapshots --owner-ids self "${arguments[@]}" 2>&1)
                code=$?
                [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : API EC2 inaccessible"; exit $CRITICAL; }
                limite=$(date -d "${jours} days ago" +%s)
                # TZ=UTC : jq 1.6 (Debian 12) décale fromdateiso8601 d'une heure en heure d'été
                nombre=$(echo "$sortie" | TZ=UTC jq -r --arg limite "$limite" \
                    '[.Snapshots[]? | select((.StartTime | fromdateiso8601) < ($limite | tonumber))] | length')
                noms=$(echo "$sortie" | TZ=UTC jq -r --arg limite "$limite" \
                    '[.Snapshots[]? | select((.StartTime | fromdateiso8601) < ($limite | tonumber)) | .SnapshotId] | join(" ")' | cut -c1-150)
                sujet="instantané(s) de plus de ${jours} jours"
                metrique="instantanes_anciens"
                ;;
            *) echo "UNKNOWN - Mode inconnu : ${mode} (volumes, adresses, instantanes)"; exit $UNKNOWN ;;
        esac
        ;;

    azure)
        command -v az >/dev/null 2>&1 || { echo "UNKNOWN - az CLI introuvable"; exit $UNKNOWN; }
        case "$mode" in
            volumes)
                sortie=$(timeout "$delai" az disk list --query "[?diskState=='Unattached']" --output json 2>&1)
                code=$?
                [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : API Azure inaccessible ($(echo "$sortie" | head -1 | cut -c1-140))"; exit $CRITICAL; }
                nombre=$(echo "$sortie" | jq -r 'length // 0')
                volume=$(echo "$sortie" | jq -r '[.[]?.diskSizeGb] | add // 0')
                noms=$(echo "$sortie" | jq -r '[.[]?.name] | join(" ")' | cut -c1-150)
                sujet="disque(s) détaché(s), ${volume} Go facturés"
                metrique="volumes_detaches"
                ;;
            adresses)
                sortie=$(timeout "$delai" az network public-ip list --query "[?ipConfiguration==null]" --output json 2>&1)
                code=$?
                [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : API Azure inaccessible"; exit $CRITICAL; }
                nombre=$(echo "$sortie" | jq -r 'length // 0')
                noms=$(echo "$sortie" | jq -r '[.[]?.name] | join(" ")' | cut -c1-150)
                sujet="adresse(s) IP publique(s) non associée(s)"
                metrique="adresses_inutilisees"
                ;;
            instantanes)
                sortie=$(timeout "$delai" az snapshot list --output json 2>&1)
                code=$?
                [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : API Azure inaccessible"; exit $CRITICAL; }
                limite=$(date -d "${jours} days ago" +%s)
                nombre=$(echo "$sortie" | TZ=UTC jq -r --arg limite "$limite" \
                    '[.[]? | select((.timeCreated | .[0:19] + "Z" | fromdateiso8601) < ($limite | tonumber))] | length' 2>/dev/null)
                noms=$(echo "$sortie" | TZ=UTC jq -r --arg limite "$limite" \
                    '[.[]? | select((.timeCreated | .[0:19] + "Z" | fromdateiso8601) < ($limite | tonumber)) | .name] | join(" ")' 2>/dev/null | cut -c1-150)
                sujet="instantané(s) de plus de ${jours} jours"
                metrique="instantanes_anciens"
                ;;
            *) echo "UNKNOWN - Mode inconnu : ${mode} (volumes, adresses, instantanes)"; exit $UNKNOWN ;;
        esac
        ;;

    *)
        echo "UNKNOWN - Fournisseur inconnu : ${famille} (aws, azure)"
        exit $UNKNOWN
        ;;
esac

[[ "$nombre" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${libelle} : réponse ${famille} illisible ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $UNKNOWN; }
perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0"

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet} — ${noms} | ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet} — ${noms} | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : aucun ${sujet} | ${perfdata}"
exit $OK
