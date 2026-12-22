#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_cluster.sh
# Description : Surveille un cluster vSphere : hôtes déconnectés ou en
#               maintenance, état de HA et DRS, et marge de basculement
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_vmware_cluster.sh -m <hotes|ha|ressources> [-C <cluster>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="hotes"
cluster=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        hotes      hôtes déconnectés, non réactifs ou en maintenance (défaut)
        ha         activation de HA et DRS sur le cluster
        ressources occupation CPU et mémoire du cluster, en pourcentage
  -C  Nom du cluster (sinon tous les clusters)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)

Prérequis : govc et jq, avec GOVC_URL et identifiants dans l'environnement.
AIDE
}

while getopts "m:C:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        C) cluster="$OPTARG" ;;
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
[[ -z "$libelle" ]] && libelle="Cluster VMware"

case "$mode" in
    hotes)      [[ -z "$seuil_warning" ]] && seuil_warning=1;  [[ -z "$seuil_critical" ]] && seuil_critical=2 ;;
    ressources) [[ -z "$seuil_warning" ]] && seuil_warning=85; [[ -z "$seuil_critical" ]] && seuil_critical=95 ;;
    ha)         ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (hotes, ha, ressources)"; exit $UNKNOWN ;;
esac

# Un objet JSON par élément de l'inventaire : seules les propriétés utiles sont
# demandées au vCenter, quel que soit le dossier où l'élément est rangé
collecter() {
    timeout "$delai" govc object.collect -json "$@" 2>&1
}
APLATIR='select(type == "object" and has("changeSet")) | .changeSet | map({key: .name, value: .val}) | from_entries'
racine="/"
[[ -n "$cluster" ]] && racine="/*/host/${cluster}"

if [[ "$mode" == "hotes" ]]; then
    json=$(collecter -type h "$racine" name runtime.connectionState runtime.inMaintenanceMode)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if [[ $code -ne 0 ]] || ! echo "$json" | jq -e . >/dev/null 2>&1; then
        [[ "$json" == *"${cluster:-/} not found"* ]] && { echo "UNKNOWN - ${libelle} : cluster ${cluster} introuvable"; exit $UNKNOWN; }
        echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi

    lignes=$(echo "$json" | jq -r "$APLATIR"' |
        [ .name, (."runtime.connectionState" // "unknown"), (."runtime.inMaintenanceMode" // false) ] | @tsv' 2>/dev/null)
    [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun hôte retourné"; exit $UNKNOWN; }

    total=0; deconnectes=""; maintenance=""
    while IFS=$'\t' read -r nom etat maintenance_active; do
        [[ -z "$nom" ]] && continue
        total=$((total + 1))
        [[ "$etat" != "connected" ]] && deconnectes+="${nom}(${etat}) "
        [[ "$maintenance_active" == "true" ]] && maintenance+="${nom} "
    done <<< "$lignes"

    nb_deconnectes=$(echo "$deconnectes" | wc -w)
    nb_maintenance=$(echo "$maintenance" | wc -w)
    perfdata="'hotes_deconnectes'=${nb_deconnectes};${seuil_warning};${seuil_critical};0 'hotes_maintenance'=${nb_maintenance};;;0 'hotes'=${total};;;0"

    if [[ $nb_deconnectes -ge $seuil_critical ]]; then
        echo "CRITICAL - ${libelle} : ${nb_deconnectes}/${total} hôte(s) injoignable(s) : ${deconnectes}| ${perfdata}"
        exit $CRITICAL
    elif [[ $nb_deconnectes -ge $seuil_warning ]]; then
        echo "WARNING - ${libelle} : ${nb_deconnectes}/${total} hôte(s) injoignable(s) : ${deconnectes}| ${perfdata}"
        exit $WARNING
    fi
    if [[ $nb_maintenance -gt 0 ]]; then
        echo "WARNING - ${libelle} : ${total} hôte(s) connectés, ${nb_maintenance} en maintenance : ${maintenance}| ${perfdata}"
        exit $WARNING
    fi
    echo "OK - ${libelle} : ${total} hôte(s), tous connectés | ${perfdata}"
    exit $OK
fi

if [[ "$mode" == "ha" ]]; then
    json=$(collecter -type c "$racine" name configurationEx)
code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if [[ $code -ne 0 ]]; then
        [[ "$json" == *"${cluster:-/} not found"* ]] && { echo "UNKNOWN - ${libelle} : cluster ${cluster} introuvable"; exit $UNKNOWN; }
        echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi
    lignes=$(echo "$json" | jq -r "$APLATIR"' |
        [ .name, (.configurationEx.dasConfig.enabled // false), (.configurationEx.drsConfig.enabled // false) ] | @tsv' 2>/dev/null)
    [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun cluster retourné"; exit $UNKNOWN; }
    total=0; sans_ha=""; sans_drs=""
    while IFS=$'\t' read -r nom ha_actif drs_actif; do
        total=$((total + 1))
        [[ "$ha_actif"  != "true" ]] && sans_ha+="${nom// /_} "
        [[ "$drs_actif" != "true" ]] && sans_drs+="${nom// /_} "
    done <<< "$lignes"
    nb_sans_ha=$(echo "$sans_ha" | wc -w)
    nb_sans_drs=$(echo "$sans_drs" | wc -w)
    perfdata="'clusters_sans_ha'=${nb_sans_ha};;1;0;${total} 'clusters_sans_drs'=${nb_sans_drs};1;;0;${total}"
    if [[ $nb_sans_ha -gt 0 ]]; then
        echo "CRITICAL - ${libelle} : HA désactivé sur ${sans_ha% }, aucun redémarrage automatique en cas de panne d'hôte | ${perfdata}"
        exit $CRITICAL
    fi
    if [[ $nb_sans_drs -gt 0 ]]; then
        echo "WARNING - ${libelle} : HA actif mais DRS désactivé sur ${sans_drs% } | ${perfdata}"
        exit $WARNING
    fi
    echo "OK - ${libelle} : HA et DRS actifs sur ${total} cluster(s) | ${perfdata}"
    exit $OK
fi

# Le cluster ne publie que sa capacité : la consommation est la somme de celle des hôtes
json=$(collecter -type h "$racine" name runtime.connectionState summary.hardware.cpuMhz summary.hardware.numCpuCores summary.hardware.memorySize summary.quickStats)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    [[ "$json" == *"${cluster:-/} not found"* ]] && { echo "UNKNOWN - ${libelle} : cluster ${cluster} introuvable"; exit $UNKNOWN; }
    echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi
read -r cpu_utilise cpu_total mem_utilise mem_total <<< "$(echo "$json" | jq -s -r '[ .[] | '"$APLATIR"' | select(."runtime.connectionState" == "connected") ] |
    [ ([.[] | ."summary.quickStats".overallCpuUsage // 0] | add // 0),
      ([.[] | (."summary.hardware.cpuMhz" // 0) * (."summary.hardware.numCpuCores" // 0)] | add // 0),
      ([.[] | ."summary.quickStats".overallMemoryUsage // 0] | add // 0),
      ([.[] | ."summary.hardware.memorySize" // 0] | add // 0) ] | map(tostring) | join(" ")' 2>/dev/null)"
[[ "${cpu_total:-0}" -eq 0 || "${mem_total:-0}" -eq 0 || "${mem_utilise:-0}" -eq 0 ]] && \
    { echo "UNKNOWN - ${libelle} : statistiques de ressources illisibles"; exit $UNKNOWN; }

taux_cpu=$(awk -v u="$cpu_utilise" -v t="$cpu_total" 'BEGIN{ printf "%.1f", u*100/t }')
# overallMemoryUsage est en Mo, totalMemory en octets
taux_mem=$(awk -v u="$mem_utilise" -v t="$mem_total" 'BEGIN{ printf "%.1f", u*1048576*100/t }')
perfdata="'cpu'=${taux_cpu}%;${seuil_warning};${seuil_critical};0;100 'memoire'=${taux_mem}%;${seuil_warning};${seuil_critical};0;100"

pire=$(awk -v a="$taux_cpu" -v b="$taux_mem" 'BEGIN{ print (a>b)?a:b }')
if awk -v v="$pire" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
    echo "CRITICAL - ${libelle} : CPU ${taux_cpu}%, mémoire ${taux_mem}% | ${perfdata}"; exit $CRITICAL
elif awk -v v="$pire" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
    echo "WARNING - ${libelle} : CPU ${taux_cpu}%, mémoire ${taux_mem}% | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : CPU ${taux_cpu}%, mémoire ${taux_mem}% | ${perfdata}"
exit $OK
