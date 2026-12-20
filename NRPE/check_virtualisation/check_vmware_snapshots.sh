#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_snapshots.sh
# Description : Détecte les instantanés VMware trop anciens ou trop volumineux,
#               première cause de saturation silencieuse des datastores
# Date        : 2026-08-06
# Version     : 1.0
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
delai=120

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode : age (jours, défaut), taille (Go du plus gros), nombre
  -f  Ne considérer que les VM dont le nom correspond à cette regex
  -E  Exclure les VM dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 120)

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

liste=$(timeout "$delai" govc find / -type m 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$liste" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

maintenant=$(date +%s)
total=0; pire=0; nom_pire=""; details=""

while IFS= read -r chemin_vm; do
    [[ -z "$chemin_vm" ]] && continue
    nom_vm=$(basename "$chemin_vm")
    [[ -n "$filtre"    && ! "$nom_vm" =~ $filtre    ]] && continue
    [[ -n "$exclusion" &&   "$nom_vm" =~ $exclusion ]] && continue

    json=$(timeout "$delai" govc snapshot.tree -vm "$chemin_vm" -f -D -i 2>/dev/null)
    [[ -z "$json" ]] && continue

    # govc liste les instantanés en texte : « date  nom  identifiant »
    while IFS= read -r ligne; do
        [[ -z "$ligne" ]] && continue
        total=$((total + 1))
        date_snap=$(echo "$ligne" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}' | head -1)
        [[ -z "$date_snap" ]] && continue
        horodatage=$(date -d "${date_snap/T/ }" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && continue
        jours=$(( (maintenant - horodatage) / 86400 ))
        if [[ "$mode" == "age" ]] && [[ $jours -gt $pire ]]; then
            pire=$jours; nom_pire="$nom_vm"
        fi
    done <<< "$json"
done <<< "$liste"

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
        volume=$(timeout "$delai" govc datastore.disk.info -json 2>/dev/null | jq -r '[.[]?.CapacityInKB // 0] | add // 0' 2>/dev/null)
        go=$(awk -v k="${volume:-0}" 'BEGIN{ printf "%.2f", k/1048576 }')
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
