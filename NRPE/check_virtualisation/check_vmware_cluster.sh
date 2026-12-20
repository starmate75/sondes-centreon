#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_cluster.sh
# Description : Surveille un cluster vSphere : hôtes déconnectés ou en
#               maintenance, état de HA et DRS, et marge de basculement
# Date        : 2026-08-06
# Version     : 1.0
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
delai=60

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
  -t  Délai maximum en secondes (défaut 60)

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

if [[ "$mode" == "hotes" ]]; then
    json=$(timeout "$delai" govc host.info -json "${cluster:+/*/host/${cluster}/*}" 2>&1)
    code=$?
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if [[ $code -ne 0 ]] || ! echo "$json" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi

    lignes=$(echo "$json" | jq -r '(.HostSystems // .hostSystems // [])[] |
        [ (.Name // .name),
          ((.Runtime // .runtime).ConnectionState // "unknown"),
          ((.Runtime // .runtime).InMaintenanceMode // false) ] | @tsv' 2>/dev/null)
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

json=$(timeout "$delai" govc object.collect -json -type c "${cluster:+/*/host/${cluster}}" 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

if [[ "$mode" == "ha" ]]; then
    ha_actif=$(echo "$json" | jq -r '[.. | objects | select(has("dasConfig")) | .dasConfig.enabled] | first // empty' 2>/dev/null)
    drs_actif=$(echo "$json" | jq -r '[.. | objects | select(has("drsConfig")) | .drsConfig.enabled] | first // empty' 2>/dev/null)
    perfdata="'ha_actif'=$([[ "$ha_actif" == "true" ]] && echo 1 || echo 0);;;0;1 'drs_actif'=$([[ "$drs_actif" == "true" ]] && echo 1 || echo 0);;;0;1"

    if [[ -z "$ha_actif" ]]; then
        echo "UNKNOWN - ${libelle} : configuration HA illisible"
        exit $UNKNOWN
    fi
    # Un cluster sans HA ne redémarre pas ses VM après la perte d'un hôte
    if [[ "$ha_actif" != "true" ]]; then
        echo "CRITICAL - ${libelle} : HA désactivé, aucun redémarrage automatique en cas de panne d'hôte | ${perfdata}"
        exit $CRITICAL
    fi
    if [[ "$drs_actif" != "true" ]]; then
        echo "WARNING - ${libelle} : HA actif mais DRS désactivé | ${perfdata}"
        exit $WARNING
    fi
    echo "OK - ${libelle} : HA et DRS actifs | ${perfdata}"
    exit $OK
fi

# Mode ressources
cpu_utilise=$(echo "$json" | jq -r '[.. | objects | select(has("overallCpuUsage")) | .overallCpuUsage] | first // 0' 2>/dev/null)
cpu_total=$(echo "$json"   | jq -r '[.. | objects | select(has("totalCpu")) | .totalCpu] | first // 0' 2>/dev/null)
mem_utilise=$(echo "$json" | jq -r '[.. | objects | select(has("overallMemoryUsage")) | .overallMemoryUsage] | first // 0' 2>/dev/null)
mem_total=$(echo "$json"   | jq -r '[.. | objects | select(has("totalMemory")) | .totalMemory] | first // 0' 2>/dev/null)

[[ "${cpu_total:-0}" -eq 0 || "${mem_total:-0}" -eq 0 ]] && \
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
