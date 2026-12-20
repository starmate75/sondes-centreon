#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_pdb.sh
# Description : Repère les PodDisruptionBudget qui n'autorisent plus aucune
#               interruption et bloqueront un drain, donc une maintenance ou
#               une mise à jour de nœud : blocage par construction (budget
#               impossible à satisfaire) ou faute de pods sains
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_pdb.sh [-n <namespace>] [-k <kubeconfig>]
#               [-C <contexte>] [-E <regex_exclusion>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Longhorn pose un PDB à 0 sur chaque instance-manager tant qu'un volume y est attaché :
# c'est son verrou volontaire, levé par Longhorn lui-même pendant un drain
readonly EXCLUSION_DEFAUT='^longhorn-system/instance-manager-'

namespace=""
kubeconfig=""
contexte=""
exclusion="$EXCLUSION_DEFAUT"
libelle="PodDisruptionBudget"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  Budget bloqué par construction (pods attendus <= pods sains exigés, par
  exemple une réplique et minAvailable: 1) : aucun drain ne passera jamais,
  même cluster sain (WARNING). Budget à zéro faute de pods sains : application
  déjà dégradée, un drain l'interromprait (WARNING).

  -n  Namespace ciblé (défaut : tous)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les PDB (namespace/nom) correspondant à cette regex
      (défaut : instance-managers de Longhorn ; '' pour tout voir)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Prérequis : kubectl et jq.
AIDE
}

while getopts "n:k:C:E:l:t:h" opt; do
    case $opt in
        n) namespace="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v kubectl >/dev/null 2>&1 || { echo "UNKNOWN - kubectl introuvable"; exit $UNKNOWN; }
command -v jq      >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get poddisruptionbudgets "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

lignes=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" --arg sep "$SEP" '.items[]
    | (.metadata.namespace + "/" + .metadata.name) as $nom
    | select($exclusion == "" or (($nom | test($exclusion)) | not))
    | [$nom, (.status.disruptionsAllowed // 0), (.status.expectedPods // 0),
       (.status.currentHealthy // 0), (.status.desiredHealthy // 0)]
    | map(tostring) | join($sep)')
[[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun PDB | 'pdb'=0;;;0"; exit $OK; }

total=0; structurels=""; degrades=""
while IFS="$SEP" read -r nom autorises attendus sains exiges; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    [[ "$autorises" -gt 0 || "$attendus" -eq 0 ]] && continue
    if [[ "$exiges" -ge "$attendus" ]]; then
        structurels+="${nom}(${exiges}/${attendus}_requis) "
    else
        degrades+="${nom}(${sains}/${attendus}_sains) "
    fi
done <<< "$lignes"

nb_structurels=$(echo "$structurels" | wc -w)
nb_degrades=$(echo "$degrades" | wc -w)
perfdata="'pdb_bloques_construction'=${nb_structurels};1;;0 'pdb_bloques_degrades'=${nb_degrades};1;;0 'pdb'=${total};;;0"
if [[ $((nb_structurels + nb_degrades)) -gt 0 ]]; then
    detail=""
    [[ -n "$structurels" ]] && detail+="bloqués par construction : $(echo "$structurels" | cut -c1-90)/ "
    [[ -n "$degrades" ]] && detail+="bloqués faute de pods sains : $(echo "$degrades" | cut -c1-90)"
    echo "WARNING - ${libelle} : $((nb_structurels + nb_degrades))/${total} PDB empêcheraient un drain, ${detail% / }| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${total} PDB, tous autorisent une interruption | ${perfdata}"
exit $OK
