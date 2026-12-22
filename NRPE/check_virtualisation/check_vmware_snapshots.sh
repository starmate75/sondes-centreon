#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_snapshots.sh
# Description : Détecte les instantanés VMware trop anciens ou trop volumineux,
#               première cause de saturation silencieuse des datastores
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_vmware_snapshots.sh -m <age|taille|nombre> [-f <regex_vm>]
#               [-E <regex_exclusion>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="age"
filtre=""
exclusion=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode : age (jours, défaut), taille (Go cumulés), nombre
  -f  Ne considérer que les VM dont le nom correspond à cette regex
  -E  Exclure les VM dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)

Prérequis : govc dans le PATH et variables GOVC_URL, GOVC_USERNAME,
GOVC_PASSWORD, GOVC_INSECURE renseignées dans l'environnement.
AIDE
}

while getopts "m:f:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v govc >/dev/null 2>&1 || { echo "UNKNOWN - govc introuvable"; exit $UNKNOWN; }
command -v jq   >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$GOVC_URL" ]] && { echo "UNKNOWN - GOVC_URL non défini dans l'environnement"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Instantanés VMware"

case "$mode" in
    age)    [[ -z "$seuil_warning" ]] && seuil_warning=3;  [[ -z "$seuil_critical" ]] && seuil_critical=7 ;;
    taille) [[ -z "$seuil_warning" ]] && seuil_warning=50; [[ -z "$seuil_critical" ]] && seuil_critical=100 ;;
    nombre) [[ -z "$seuil_warning" ]] && seuil_warning=5;  [[ -z "$seuil_critical" ]] && seuil_critical=10 ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (age, taille, nombre)"; exit $UNKNOWN ;;
esac

# Un objet JSON par élément de l'inventaire : seules les propriétés utiles sont
# demandées au vCenter, quel que soit le dossier où l'élément est rangé
collecter() {
    timeout "$delai" govc object.collect -json "$@" 2>&1
}
APLATIR='select(type == "object" and has("changeSet")) | .changeSet | map({key: .name, value: .val}) | from_entries'

proprietes=(name snapshot)
[[ "$mode" == "taille" ]] && proprietes+=(layoutEx)
json=$(collecter -type m / "${proprietes[@]}")
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# Une ligne par VM ayant des instantanés : nombre, date du plus ancien, octets.
# Taille : fichiers propres aux instantanés (.vmsn, .vmem) et disques delta -00000N
lignes=$(echo "$json" | jq -r --arg filtre "$filtre" --arg exclusion "$exclusion" "$APLATIR"' |
    select($filtre == "" or (.name | test($filtre))) |
    select($exclusion == "" or (.name | test($exclusion) | not)) |
    select(.snapshot != null) |
    [ .snapshot.rootSnapshotList[]? | recurse(.childSnapshotList[]?) | .createTime ] as $dates |
    [ .name, ($dates | length), ($dates | min // ""),
      ([ .layoutEx.file[]? | select((.type | test("^snapshot")) or (.name | test("-[0-9]{6}(-delta|-sesparse)?\\.vmdk$"))) | .size ] | add // 0) ] | @tsv' 2>&1)
if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - ${libelle} : inventaire illisible ($(echo "$lignes" | head -1 | cut -c1-120))"
    exit $UNKNOWN
fi
if ! echo "$json" | jq -s -e 'length > 0' >/dev/null 2>&1; then
    echo "UNKNOWN - ${libelle} : aucune VM retournée"
    exit $UNKNOWN
fi

maintenant=$(date +%s)
total=0; pire=0; nom_pire=""; octets_total=0
while IFS=$'\t' read -r nom_vm nombre plus_ancien octets; do
    [[ -z "$nom_vm" ]] && continue
    total=$((total + nombre))
    octets_total=$((octets_total + octets))
    horodatage=$(date -d "$plus_ancien" +%s 2>/dev/null)
    [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date d'instantané illisible sur ${nom_vm} (${plus_ancien})"; exit $UNKNOWN; }
    jours=$(( (maintenant - horodatage) / 86400 ))
    if [[ -z "$nom_pire" || $jours -gt $pire ]]; then
        pire=$jours; nom_pire="$nom_vm"
    fi
done <<< "$lignes"

case "$mode" in
    age)
        perfdata="'age_max'=${pire}j;${seuil_warning};${seuil_critical};0 'instantanes'=${total};;;0"
        if [[ $total -eq 0 ]]; then
            echo "OK - ${libelle} : aucun instantané | ${perfdata}"
            exit $OK
        fi
        if [[ $pire -ge $seuil_critical ]]; then
            echo "CRITICAL - ${libelle} : ${total} instantané(s), le plus ancien a ${pire} jours (${nom_pire}) | ${perfdata}"
            exit $CRITICAL
        elif [[ $pire -ge $seuil_warning ]]; then
            echo "WARNING - ${libelle} : ${total} instantané(s), le plus ancien a ${pire} jours (${nom_pire}) | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} instantané(s), le plus ancien a ${pire} jours | ${perfdata}"
        exit $OK
        ;;
    nombre)
        perfdata="'instantanes'=${total};${seuil_warning};${seuil_critical};0"
        if [[ $total -ge $seuil_critical ]]; then
            echo "CRITICAL - ${libelle} : ${total} instantané(s) présents | ${perfdata}"; exit $CRITICAL
        elif [[ $total -ge $seuil_warning ]]; then
            echo "WARNING - ${libelle} : ${total} instantané(s) présents | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} instantané(s) présents | ${perfdata}"
        exit $OK
        ;;
    taille)
        # La taille se lit sur les fichiers delta des datastores
        go=$(LC_ALL=C awk -v o="$octets_total" 'BEGIN{ printf "%.2f", o/1073741824 }')
        perfdata="'taille'=${go}GB;${seuil_warning};${seuil_critical};0 'instantanes'=${total};;;0"
        if awk -v v="$go" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${go} Go occupés par ${total} instantané(s) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$go" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${go} Go occupés par ${total} instantané(s) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${go} Go occupés par ${total} instantané(s) | ${perfdata}"
        exit $OK
        ;;
esac
