#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_datastore.sh
# Description : Surveille l'occupation des datastores VMware et leur
#               sur-allocation (provisionnement dynamique dépassant la capacité)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_vmware_datastore.sh -m <occupation|surallocation|accessibilite>
#               [-d <datastore>] [-f <regex>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="occupation"
datastore=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        occupation     pourcentage utilisé du datastore le plus rempli (défaut)
        surallocation  rapport entre espace provisionné et capacité réelle, en %
        accessibilite  datastores inaccessibles
  -d  Restreindre à ce datastore
  -f  Ne considérer que les datastores dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)

Prérequis : govc et jq, avec GOVC_URL et identifiants dans l'environnement.
AIDE
}

while getopts "m:d:f:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        d) datastore="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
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
[[ -z "$libelle" ]] && libelle="Datastores VMware"

case "$mode" in
    occupation)    [[ -z "$seuil_warning" ]] && seuil_warning=85;  [[ -z "$seuil_critical" ]] && seuil_critical=95 ;;
    surallocation) [[ -z "$seuil_warning" ]] && seuil_warning=150; [[ -z "$seuil_critical" ]] && seuil_critical=200 ;;
    accessibilite) [[ -z "$seuil_warning" ]] && seuil_warning=1;   [[ -z "$seuil_critical" ]] && seuil_critical=1 ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (occupation, surallocation, accessibilite)"; exit $UNKNOWN ;;
esac

# Un objet JSON par élément de l'inventaire : seules les propriétés utiles sont
# demandées au vCenter, quel que soit le dossier où l'élément est rangé
collecter() {
    timeout "$delai" govc object.collect -json "$@" 2>&1
}
APLATIR='select(type == "object" and has("changeSet")) | .changeSet | map({key: .name, value: .val}) | from_entries'

json=$(collecter -type s / name summary)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

lignes=$(echo "$json" | jq -r --arg nom "$datastore" "$APLATIR"' | select($nom == "" or .name == $nom) |
    [ .name, (.summary.capacity // 0), (.summary.freeSpace // 0), (.summary.uncommitted // 0),
      (.summary.accessible | tostring) ] | @tsv' 2>/dev/null)
[[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun datastore retourné"; exit $UNKNOWN; }

pire=-1; nom_pire=""; nombre=0; perfdata=""; inaccessibles=""
while IFS=$'\t' read -r nom capacite libre non_engage accessible; do
    [[ -z "$nom" ]] && continue
    [[ -n "$filtre" && ! "$nom" =~ $filtre ]] && continue
    nombre=$((nombre + 1))
    [[ "$accessible" == "false" ]] && inaccessibles+="${nom// /_} "
    [[ "${capacite:-0}" -eq 0 ]] && continue

    case "$mode" in
        occupation)
            valeur=$(awk -v c="$capacite" -v l="$libre" 'BEGIN{ printf "%.1f", (c-l)*100/c }')
            ;;
        surallocation)
            # Provisionné = utilisé + engagements non encore consommés
            valeur=$(awk -v c="$capacite" -v l="$libre" -v u="${non_engage:-0}" 'BEGIN{ printf "%.1f", (c-l+u)*100/c }')
            ;;
        accessibilite)
            valeur=0
            ;;
    esac
    nom_propre=${nom//\'/}
    perfdata+="'${nom_propre}'=${valeur}%;${seuil_warning};${seuil_critical};0 "
    if awk -v a="$valeur" -v b="$pire" 'BEGIN{ exit !(a > b) }'; then
        pire="$valeur"; nom_pire="$nom"
    fi
done <<< "$lignes"

[[ $nombre -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun datastore ne correspond au filtre"; exit $UNKNOWN; }

if [[ "$mode" == "accessibilite" ]]; then
    nb_inaccessibles=$(echo "$inaccessibles" | wc -w)
    perfdata="'datastores_inaccessibles'=${nb_inaccessibles};${seuil_warning};${seuil_critical};0 'datastores'=${nombre};;;0"
    if [[ $nb_inaccessibles -ge $seuil_critical ]]; then
        echo "CRITICAL - ${libelle} : ${nb_inaccessibles} datastore(s) inaccessible(s) : ${inaccessibles}| ${perfdata}"
        exit $CRITICAL
    fi
    echo "OK - ${libelle} : ${nombre} datastore(s), tous accessibles | ${perfdata}"
    exit $OK
fi

[[ -z "$perfdata" ]] && { echo "UNKNOWN - ${libelle} : capacité illisible (datastores inaccessibles ?)"; exit $UNKNOWN; }
etiquette="occupé"
[[ "$mode" == "surallocation" ]] && etiquette="provisionné"

if awk -v v="$pire" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : ${nom_pire} ${etiquette} à ${pire}% | ${perfdata}"
    exit $CRITICAL
elif awk -v v="$pire" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : ${nom_pire} ${etiquette} à ${pire}% | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${nombre} datastore(s), plus chargé ${nom_pire} ${etiquette} à ${pire}% | ${perfdata}"
exit $OK
