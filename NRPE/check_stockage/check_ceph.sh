#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ceph.sh
# Description : Supervise un cluster Ceph : santé globale, OSD hors service,
#               groupes de placement dégradés et occupation des pools
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_ceph.sh -m <sante|osd|pg|occupation> [-C <conf>] [-k <cle>]
#               [-i <identifiant>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="sante"
fichier_conf=""
cle=""
identifiant=""
seuil_warning=""
seuil_critical=""
libelle="Ceph"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        sante      état global rapporté par le cluster (défaut)
        osd        OSD hors service ou hors du cluster
        pg         groupes de placement dégradés ou incomplets
        occupation occupation du cluster, en pourcentage
  -C  Fichier de configuration Ceph
  -k  Trousseau (keyring)
  -i  Identifiant client, ex: admin
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "m:C:k:i:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        k) cle="$OPTARG" ;;
        i) identifiant="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v ceph >/dev/null 2>&1 || { echo "UNKNOWN - ceph introuvable"; exit $UNKNOWN; }
command -v jq   >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

arguments=()
[[ -n "$fichier_conf" ]] && arguments+=(-c "$fichier_conf")
[[ -n "$cle"          ]] && arguments+=(-k "$cle")
[[ -n "$identifiant"  ]] && arguments+=(--id "$identifiant")

interroger() {
    timeout "$delai" ceph "${arguments[@]}" "$@" --format json 2>&1
}

verifier() {
    local sortie="$1" code="$2"
    [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
    if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
        exit $CRITICAL
    fi
}

case "$mode" in
    sante)
        sortie=$(interroger status); verifier "$sortie" $?
        etat=$(echo "$sortie" | jq -r '.health.status // "INCONNU"')
        messages=$(echo "$sortie" | jq -r '[.health.checks | to_entries[]? | .key + ": " + (.value.summary.message // "")] | join(" / ")' 2>/dev/null | cut -c1-160)
        osd_actifs=$(echo "$sortie" | jq -r '.osdmap.num_up_osds // .osdmap.osdmap.num_up_osds // 0')
        osd_total=$(echo "$sortie" | jq -r '.osdmap.num_osds // .osdmap.osdmap.num_osds // 0')
        perfdata="'osd_actifs'=${osd_actifs};;;0;${osd_total} 'osd_total'=${osd_total};;;0"

        case "$etat" in
            HEALTH_OK)   echo "OK - ${libelle} : cluster sain, ${osd_actifs}/${osd_total} OSD actifs | ${perfdata}"; exit $OK ;;
            HEALTH_WARN) echo "WARNING - ${libelle} : ${messages} | ${perfdata}"; exit $WARNING ;;
            HEALTH_ERR)  echo "CRITICAL - ${libelle} : ${messages} | ${perfdata}"; exit $CRITICAL ;;
            *)           echo "UNKNOWN - ${libelle} : état ${etat}"; exit $UNKNOWN ;;
        esac
        ;;

    osd)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=2
        sortie=$(interroger osd tree); verifier "$sortie" $?
        total=$(echo "$sortie" | jq -r '[.nodes[]? | select(.type == "osd")] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun OSD retourné par le cluster"; exit $UNKNOWN; }
        hors_service=$(echo "$sortie" | jq -r '[.nodes[]? | select(.type == "osd" and .status != "up")] | length')
        noms=$(echo "$sortie" | jq -r '[.nodes[]? | select(.type == "osd" and .status != "up") | .name] | join(" ")' | cut -c1-140)

        perfdata="'osd_hors_service'=${hors_service};${seuil_warning};${seuil_critical};0 'osd_total'=${total};;;0"
        if [[ "$hors_service" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${hors_service}/${total} OSD hors service : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$hors_service" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${hors_service}/${total} OSD hors service : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} OSD, tous actifs | ${perfdata}"
        exit $OK
        ;;

    pg)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=100
        sortie=$(interroger pg stat); verifier "$sortie" $?
        total=$(echo "$sortie" | jq -r '.num_pgs // 0')
        # Tout ce qui n'est pas active+clean mérite attention
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun PG retourné par le cluster"; exit $UNKNOWN; }
        degrades=$(echo "$sortie" | jq -r '[.num_pg_by_state[]? | select(.name | test("degraded|undersized|incomplete|stale|inconsistent|down")) | .num] | add // 0')
        etats=$(echo "$sortie" | jq -r '[.num_pg_by_state[]? | .name + ":" + (.num|tostring)] | join(" ")' | cut -c1-140)

        perfdata="'pg_degrades'=${degrades};${seuil_warning};${seuil_critical};0 'pg_total'=${total};;;0"
        if [[ "$degrades" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${degrades}/${total} PG dégradés (${etats}) | ${perfdata}"; exit $CRITICAL
        elif [[ "$degrades" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${degrades}/${total} PG dégradés (${etats}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} PG, tous propres | ${perfdata}"
        exit $OK
        ;;

    occupation)
        [[ -z "$seuil_warning"  ]] && seuil_warning=75
        [[ -z "$seuil_critical" ]] && seuil_critical=85
        sortie=$(interroger df); verifier "$sortie" $?
        utilise=$(echo "$sortie" | jq -r '.stats.total_used_raw_bytes // 0')
        total=$(echo "$sortie" | jq -r '.stats.total_bytes // 0')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : capacités illisibles"; exit $UNKNOWN; }

        taux=$(awk -v u="$utilise" -v t="$total" 'BEGIN{ printf "%.1f", u*100/t }')
        to=$(awk -v t="$total" 'BEGIN{ printf "%.1f", t/1099511627776 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'capacite'=${to}TB;;;0"

        # Au-delà du seuil « full ratio », Ceph bloque les écritures
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${taux}% de ${to} To utilisés | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${taux}% de ${to} To utilisés | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${taux}% de ${to} To utilisés | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, osd, pg, occupation)"
        exit $UNKNOWN
        ;;
esac
