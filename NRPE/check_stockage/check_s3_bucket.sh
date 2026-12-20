#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_s3_bucket.sh
# Description : Surveille un bucket S3 ou MinIO : volume stocké, nombre d'objets
#               et fraîcheur du dernier dépôt, pour détecter une sauvegarde
#               distante qui a cessé d'alimenter le bucket
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_s3_bucket.sh -b <bucket> -m <taille|objets|fraicheur>
#               [-p <prefixe>] [-E <endpoint>] [-P <profil>] [-r <region>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

bucket=""
mode=""
prefixe=""
point_terminaison=""
profil=""
region=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -b <bucket> -m <mode> [options]

  -b  Nom du bucket (obligatoire)
  -m  Mode (obligatoire) :
        taille    volume stocké, en Go
        objets    nombre d'objets (alerte si trop BAS)
        fraicheur âge du dernier objet déposé, en heures
  -p  Préfixe pour restreindre l'analyse à un dossier
  -E  Point de terminaison personnalisé (MinIO, Scaleway, OVH…)
  -P  Profil AWS CLI
  -r  Région
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 60)

Prérequis : aws CLI configuré (identifiants par profil ou variables d'environnement).
AIDE
}

while getopts "b:m:p:E:P:r:w:c:l:t:h" opt; do
    case $opt in
        b) bucket="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        p) prefixe="$OPTARG" ;;
        E) point_terminaison="$OPTARG" ;;
        P) profil="$OPTARG" ;;
        r) region="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$bucket" ]] && { echo "UNKNOWN - Bucket manquant (-b)"; exit $UNKNOWN; }
[[ -z "$mode"   ]] && { echo "UNKNOWN - Mode manquant (-m)";   exit $UNKNOWN; }
command -v aws >/dev/null 2>&1 || { echo "UNKNOWN - aws CLI introuvable"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Bucket ${bucket}"

arguments=(s3api list-objects-v2 --bucket "$bucket" --output json)
[[ -n "$prefixe"           ]] && arguments+=(--prefix "$prefixe")
[[ -n "$point_terminaison" ]] && arguments+=(--endpoint-url "$point_terminaison")
[[ -n "$profil"            ]] && arguments+=(--profile "$profil")
[[ -n "$region"            ]] && arguments+=(--region "$region")

sortie=$(timeout "$delai" aws "${arguments[@]}" 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : accès impossible ($(echo "$sortie" | grep -viE '^$' | head -1 | cut -c1-140))"
    exit $CRITICAL
fi

command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
nombre=$(echo "$sortie" | jq -r '.Contents // [] | length')
octets=$(echo "$sortie" | jq -r '[.Contents[]?.Size] | add // 0')
derniere_date=$(echo "$sortie" | jq -r '[.Contents[]?.LastModified] | sort | last // empty')

case "$mode" in
    taille)
        [[ -z "$seuil_warning"  ]] && seuil_warning=500
        [[ -z "$seuil_critical" ]] && seuil_critical=1000
        go=$(awk -v o="$octets" 'BEGIN{ printf "%.2f", o/1073741824 }')
        perfdata="'taille'=${go}GB;${seuil_warning};${seuil_critical};0 'objets'=${nombre};;;0"
        if awk -v v="$go" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${go} Go pour ${nombre} objet(s) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$go" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${go} Go pour ${nombre} objet(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${go} Go pour ${nombre} objet(s) | ${perfdata}"
        exit $OK
        ;;

    objets)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=0
        perfdata="'objets'=${nombre};${seuil_warning};${seuil_critical};0"
        # Un bucket qui se vide est le signe d'une rétention trop agressive ou d'une purge
        if [[ "$nombre" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} objet(s) | ${perfdata}"; exit $CRITICAL
        elif [[ "$nombre" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} objet(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} objet(s) | ${perfdata}"
        exit $OK
        ;;

    fraicheur)
        [[ -z "$seuil_warning"  ]] && seuil_warning=26
        [[ -z "$seuil_critical" ]] && seuil_critical=50
        if [[ -z "$derniere_date" ]]; then
            echo "CRITICAL - ${libelle} : aucun objet dans le bucket"
            exit $CRITICAL
        fi
        horodatage=$(date -d "$derniere_date" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${derniere_date})"; exit $UNKNOWN; }
        age=$(( ($(date +%s) - horodatage) / 3600 ))
        dernier_nom=$(echo "$sortie" | jq -r '[.Contents[]?] | sort_by(.LastModified) | last | .Key // "?"')

        perfdata="'age_heures'=${age};${seuil_warning};${seuil_critical};0 'objets'=${nombre};;;0"
        if [[ "$age" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : dernier dépôt il y a ${age}h (${dernier_nom}) | ${perfdata}"; exit $CRITICAL
        elif [[ "$age" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : dernier dépôt il y a ${age}h (${dernier_nom}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : dernier dépôt il y a ${age}h (${dernier_nom}), ${nombre} objet(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (taille, objets, fraicheur)"
        exit $UNKNOWN
        ;;
esac
