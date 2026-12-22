#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_borg.sh
# Description : Supervise un dépôt BorgBackup : âge de la dernière archive,
#               nombre d'archives, taux de déduplication et verrou résiduel
#               laissé par une sauvegarde interrompue
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_borg.sh -r <depot> -m <age|nombre|taille|verrou>
#               [-P <fichier_motdepasse>] [-w <warn>] [-c <crit>] [-f <regex>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

depot=""
mode=""
fichier_motdepasse=""
seuil_warning=""
seuil_critical=""
filtre=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -r <depot> -m <mode> [options]

  -r  Dépôt Borg, ex: /mnt/nas/borg ou utilisateur@hote:/depot (obligatoire)
  -m  Mode (obligatoire) :
        age    âge en heures de la dernière archive
        nombre nombre d'archives (alerte si trop BAS)
        taille volume réellement occupé sur disque, en Go
        verrou présence d'un verrou résiduel bloquant les prochaines sauvegardes
  -P  Fichier contenant la phrase de passe (sinon BORG_PASSPHRASE)
  -w  Seuil warning
  -c  Seuil critical
  -f  Ne considérer que les archives dont le nom correspond à cette regex
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)
AIDE
}

while getopts "r:m:P:w:c:f:l:t:h" opt; do
    case $opt in
        r) depot="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        P) fichier_motdepasse="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$depot" ]] && { echo "UNKNOWN - Dépôt manquant (-r)"; exit $UNKNOWN; }
[[ -z "$mode"  ]] && { echo "UNKNOWN - Mode manquant (-m)";  exit $UNKNOWN; }
command -v borg >/dev/null 2>&1 || { echo "UNKNOWN - borg introuvable"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1   || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

if [[ -n "$fichier_motdepasse" ]]; then
    [[ ! -r "$fichier_motdepasse" ]] && { echo "UNKNOWN - Fichier de phrase de passe illisible"; exit $UNKNOWN; }
    BORG_PASSPHRASE=$(head -1 "$fichier_motdepasse")
    export BORG_PASSPHRASE
fi
# Sans cela, borg attend une confirmation interactive sur un dépôt inconnu
export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes

# Compare une valeur à un seuil, seuil vide = jamais atteint
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" 'BEGIN { exit !(v >= s) }'
}

if [[ "$mode" == "verrou" ]]; then
    [[ -z "$libelle" ]] && libelle="Verrou Borg"
    sortie=$(timeout "$delai" borg with-lock "$depot" true 2>&1)
    code=$?
    if [[ $code -eq 0 ]]; then
        echo "OK - ${libelle} : dépôt disponible | 'verrou'=0;;;0;1"
        exit $OK
    fi
    if echo "$sortie" | grep -qi 'lock'; then
        echo "CRITICAL - ${libelle} : verrou résiduel, les sauvegardes suivantes échoueront (borg break-lock) | 'verrou'=1;;;0;1"
        exit $CRITICAL
    fi
    echo "CRITICAL - ${libelle} : dépôt inaccessible ($(echo "$sortie" | grep -vi '^warning' | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

if [[ "$mode" == "taille" ]]; then
    [[ -z "$libelle" ]] && libelle="Volume Borg"
    sortie=$(timeout "$delai" borg info --json "$depot" 2>&1)
    code=$?
    # Les avertissements de borg précèdent le JSON
    [[ $code -le 1 ]] && sortie=$(sed -n '/^{/,$p' <<< "$sortie")
    if [[ $code -gt 1 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : dépôt inaccessible ($(echo "$sortie" | grep -vi '^warning' | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi
    unique=$(echo "$sortie" | jq -r '.cache.stats.unique_csize // 0')
    original=$(echo "$sortie" | jq -r '.cache.stats.total_size // 0')
    go=$(awk -v o="$unique" 'BEGIN{ printf "%.2f", o/1073741824 }')
    ratio=$(awk -v u="$unique" -v t="$original" 'BEGIN{ if (u==0) print 0; else printf "%.1f", t/u }')

    perfdata="'taille'=${go}GB;${seuil_warning};${seuil_critical};0 'ratio_deduplication'=${ratio};;;0"
    if depasse "$go" "$seuil_critical"; then
        echo "CRITICAL - ${libelle} : ${go} Go occupés (déduplication x${ratio}) | ${perfdata}"; exit $CRITICAL
    elif depasse "$go" "$seuil_warning"; then
        echo "WARNING - ${libelle} : ${go} Go occupés (déduplication x${ratio}) | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${go} Go occupés, déduplication x${ratio} | ${perfdata}"
    exit $OK
fi

sortie=$(timeout "$delai" borg list --json "$depot" 2>&1)
code=$?
if [[ $code -eq 124 ]]; then
    echo "CRITICAL - Borg : délai de ${delai}s dépassé sur ${depot}"; exit $CRITICAL
fi
[[ $code -le 1 ]] && sortie=$(sed -n '/^{/,$p' <<< "$sortie")
if [[ $code -gt 1 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - Borg : dépôt inaccessible ($(echo "$sortie" | grep -vi '^warning' | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

filtre_jq='.archives'
[[ -n "$filtre" ]] && filtre_jq=".archives | map(select(.name | test(\"${filtre}\")))"
nombre=$(echo "$sortie" | jq -r "${filtre_jq} | length" 2>/dev/null)

case "$mode" in
    nombre)
        [[ -z "$libelle" ]] && libelle="Archives Borg"
        perfdata="'archives'=${nombre};${seuil_warning};${seuil_critical};0"
        # Un nombre d'archives trop BAS révèle une rétention qui a trop purgé
        if [[ -n "$seuil_critical" ]] && [[ "$nombre" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nombre} archive(s) | ${perfdata}"; exit $CRITICAL
        elif [[ -n "$seuil_warning" ]] && [[ "$nombre" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nombre} archive(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} archive(s) | ${perfdata}"
        exit $OK
        ;;

    age)
        [[ -z "$libelle" ]] && libelle="Dernière archive Borg"
        if [[ "$nombre" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucune archive dans le dépôt"
            exit $CRITICAL
        fi
        derniere=$(echo "$sortie" | jq -r "${filtre_jq} | sort_by(.time) | last" 2>/dev/null)
        date_derniere=$(echo "$derniere" | jq -r '.time')
        nom_derniere=$(echo "$derniere" | jq -r '.name')
        horodatage=$(date -d "$date_derniere" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date illisible (${date_derniere})"; exit $UNKNOWN; }
        age=$(( ($(date +%s) - horodatage) / 3600 ))

        perfdata="'age_heures'=${age};${seuil_warning};${seuil_critical};0 'archives'=${nombre};;;0"
        if depasse "$age" "$seuil_critical"; then
            echo "CRITICAL - ${libelle} : ${age}h (${nom_derniere}) | ${perfdata}"; exit $CRITICAL
        elif depasse "$age" "$seuil_warning"; then
            echo "WARNING - ${libelle} : ${age}h (${nom_derniere}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${age}h (${nom_derniere}), ${nombre} archive(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (age, nombre, taille, verrou)"
        exit $UNKNOWN
        ;;
esac
