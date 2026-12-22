#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_vm_orphelines.sh
# Description : Débusque ce qui consomme du stockage sans servir : VM orphelines
#               ou inaccessibles, VM éteintes depuis longtemps et VMware Tools
#               obsolètes ou arrêtés
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_vmware_vm_orphelines.sh -m <orphelines|eteintes|tools>
#               [-f <regex>] [-E <regex_exclusion>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="orphelines"
filtre=""
exclusion=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        orphelines VM en état orphaned ou inaccessible (défaut)
        eteintes   VM éteintes, à confronter à l'inventaire
        tools      VMware Tools arrêtés ou obsolètes sur les VM allumées
  -f  Ne considérer que les VM dont le nom correspond à cette regex
  -E  Exclure les VM dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 50)

Prérequis : govc et jq, avec GOVC_URL et identifiants dans l'environnement.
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
[[ -z "$libelle" ]] && libelle="VM VMware"

case "$mode" in
    orphelines) [[ -z "$seuil_warning" ]] && seuil_warning=1;  [[ -z "$seuil_critical" ]] && seuil_critical=1 ;;
    eteintes)   [[ -z "$seuil_warning" ]] && seuil_warning=10; [[ -z "$seuil_critical" ]] && seuil_critical=30 ;;
    tools)      [[ -z "$seuil_warning" ]] && seuil_warning=5;  [[ -z "$seuil_critical" ]] && seuil_critical=20 ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (orphelines, eteintes, tools)"; exit $UNKNOWN ;;
esac

# Un objet JSON par élément de l'inventaire : seules les propriétés utiles sont
# demandées au vCenter, quel que soit le dossier où l'élément est rangé
collecter() {
    timeout "$delai" govc object.collect -json "$@" 2>&1
}
APLATIR='select(type == "object" and has("changeSet")) | .changeSet | map({key: .name, value: .val}) | from_entries'

json=$(collecter -type m / name runtime.connectionState runtime.powerState guest.toolsStatus guest.toolsVersionStatus2)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]]; then
    echo "CRITICAL - ${libelle} : vCenter injoignable ($(echo "$json" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

lignes=$(echo "$json" | jq -r "$APLATIR"' |
    [ .name, (."runtime.connectionState" // "unknown"), (."runtime.powerState" // "unknown"),
      (."guest.toolsStatus" // "toolsNotInstalled"), (."guest.toolsVersionStatus2" // "") ] | @tsv' 2>/dev/null)
[[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucune VM retournée"; exit $UNKNOWN; }

total=0; concernees=""
while IFS=$'\t' read -r nom connexion alimentation tools version_tools; do
    [[ -z "$nom" ]] && continue
    [[ -n "$filtre"    && ! "$nom" =~ $filtre    ]] && continue
    [[ -n "$exclusion" &&   "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))

    case "$mode" in
        orphelines)
            [[ "$connexion" == "orphaned" || "$connexion" == "inaccessible" || "$connexion" == "invalid" ]] && \
                concernees+="${nom// /_}(${connexion}) "
            ;;
        eteintes)
            [[ "$alimentation" == "poweredOff" ]] && concernees+="${nom// /_} "
            ;;
        tools)
            # Les Tools ne comptent que sur une VM allumée, et une VM ne compte qu'une fois
            if [[ "$alimentation" == "poweredOn" ]]; then
                if [[ "$tools" == "toolsNotRunning" || "$tools" == "toolsNotInstalled" ]]; then
                    concernees+="${nom// /_}(${tools}) "
                elif [[ "$version_tools" == "guestToolsNeedUpgrade" ]]; then
                    concernees+="${nom// /_}(obsolètes) "
                fi
            fi
            ;;
    esac
done <<< "$lignes"

nombre=$(echo "$concernees" | wc -w)
apercu=$(echo "$concernees" | cut -c1-150)

case "$mode" in
    orphelines) sujet="VM orpheline(s) ou inaccessible(s)"; metrique="vm_orphelines" ;;
    eteintes)   sujet="VM éteinte(s)";                      metrique="vm_eteintes" ;;
    tools)      sujet="VM avec des Tools en défaut";        metrique="vm_tools_defaut" ;;
esac

perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0 'vm_total'=${total};;;0"

if [[ $nombre -ge $seuil_critical ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet} sur ${total} : ${apercu}| ${perfdata}"
    exit $CRITICAL
elif [[ $nombre -ge $seuil_warning ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet} sur ${total} : ${apercu}| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${nombre} ${sujet} sur ${total} | ${perfdata}"
exit $OK
