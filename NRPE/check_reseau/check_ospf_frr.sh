#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ospf_frr.sh
# Description : Surveille les adjacences OSPF d'un routeur Linux sous FRR depuis
#               la machine elle-même : voisins hors état Full et routes apprises.
#               Équivalent NRPE de check_ospf.sh
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_ospf_frr.sh [-m <voisins|routes>] [-n <nb_attendu>]
#               [-V <vrf>] [-6] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="voisins"
nb_attendu=""
vrf=""
ipv6=0
seuil_warning=""
seuil_critical=""
libelle="OSPF"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        voisins adjacences qui ne sont pas en état Full (défaut)
        routes  routes OSPF présentes dans la table
  -n  Nombre d'adjacences attendues
  -V  VRF à interroger
  -6  Interroger OSPFv3 (IPv6)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

À exécuter sur le routeur. Nécessite vtysh et l'appartenance au groupe frrvty.
AIDE
}

while getopts "m:n:V:w:c:l:t:6h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) nb_attendu="$OPTARG" ;;
        V) vrf="$OPTARG" ;;
        6) ipv6=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v vtysh >/dev/null 2>&1 || { echo "UNKNOWN - vtysh introuvable (FRR ou Quagga absent)"; exit $UNKNOWN; }
command -v jq    >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

protocole="ospf"
[[ $ipv6 -eq 1 ]] && protocole="ospf6"
prefixe_vrf=""
[[ -n "$vrf" ]] && prefixe_vrf="vrf ${vrf} "

if [[ "$mode" == "routes" ]]; then
    [[ -z "$seuil_warning"  ]] && seuil_warning=1
    [[ -z "$seuil_critical" ]] && seuil_critical=0
    famille_ip="ip"
    [[ $ipv6 -eq 1 ]] && famille_ip="ipv6"
    sortie=$(timeout "$delai" vtysh -c "show ${famille_ip} route ${prefixe_vrf}${protocole} json" 2>&1)
    if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
        # FRR n'expose pas toujours cette vue en JSON : repli sur le comptage texte
        sortie=$(timeout "$delai" vtysh -c "show ${famille_ip} route ${prefixe_vrf}${protocole}" 2>&1)
        if echo "$sortie" | grep -qiE 'permission denied|cannot connect|failed to connect'; then
            echo "UNKNOWN - ${libelle} : vtysh inaccessible (droits ou démon arrêté)"
            exit $UNKNOWN
        fi
        nombre=$(echo "$sortie" | grep -cE '^O')
    else
        nombre=$(echo "$sortie" | jq -r 'keys | length // 0')
    fi
    perfdata="'routes'=${nombre};${seuil_warning};${seuil_critical};0"

    # L'effondrement du nombre de routes traduit une perte d'adjacence
    if [[ "${nombre:-0}" -le "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${nombre} route(s) OSPF | ${perfdata}"; exit $CRITICAL
    elif [[ "${nombre:-0}" -le "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${nombre} route(s) OSPF | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${nombre} route(s) OSPF apprises | ${perfdata}"
    exit $OK
fi

[[ "$mode" != "voisins" ]] && { echo "UNKNOWN - Mode inconnu : ${mode} (voisins, routes)"; exit $UNKNOWN; }
[[ -z "$seuil_warning"  ]] && seuil_warning=1
[[ -z "$seuil_critical" ]] && seuil_critical=1
commande_voisins="ip ospf ${prefixe_vrf}"
[[ $ipv6 -eq 1 ]] && commande_voisins="ipv6 ospf6 ${prefixe_vrf}"
commande_voisins="${commande_voisins% }"

sortie=$(timeout "$delai" vtysh -c "show ${commande_voisins} neighbor json" 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -qiE 'permission denied|cannot connect|no such'; then
    echo "UNKNOWN - ${libelle} : vtysh inaccessible (droits ou démon ${protocole}d arrêté)"
    exit $UNKNOWN
fi
if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : réponse de vtysh illisible ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

# FRR indexe les voisins par identifiant de routeur, chacun portant une liste
etats=$(echo "$sortie" | jq -r '
    # OSPFv2 : objet { routeur: [voisins] } ; OSPFv3 : tableau de voisins
    [ .. | objects | select(has("neighbors")) | .neighbors ] | first // {} |
    if type == "array" then .[] | [(.neighborId // "?"), (.state // .nbrState // "?")]
    else to_entries[] | .key as $routeur | .value[]? | [$routeur, (.nbrState // .state // "?")] end | @tsv' 2>/dev/null)

[[ -z "$etats" ]] && { echo "CRITICAL - ${libelle} : aucune adjacence ${protocole} établie | 'adjacences'=0;;;0"; exit $CRITICAL; }

total=0; incomplets=""
while IFS=$'\t' read -r routeur etat; do
    [[ -z "$routeur" ]] && continue
    total=$((total + 1))
    # L'état porte la forme « Full/DR » ou « 2-Way/DROther »
    if [[ "$etat" != Full* && "$etat" != 2-Way* ]]; then
        incomplets+="${routeur}(${etat}) "
    fi
done <<< "$etats"

nombre=$(echo "$incomplets" | wc -w)
perfdata="'adjacences_incompletes'=${nombre};${seuil_warning};${seuil_critical};0 'adjacences'=${total};;;0"

if [[ -n "$nb_attendu" ]] && [[ "$total" -lt "$nb_attendu" ]]; then
    echo "CRITICAL - ${libelle} : ${total} adjacence(s) au lieu de ${nb_attendu} attendues | ${perfdata}"
    exit $CRITICAL
fi
if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${total} adjacence(s) incomplète(s) — $(echo "$incomplets" | cut -c1-140)| ${perfdata}"; exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${total} adjacence(s) incomplète(s) — $(echo "$incomplets" | cut -c1-140)| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${total} adjacence(s) ${protocole} opérationnelle(s) | ${perfdata}"
exit $OK
