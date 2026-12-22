#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_swarm_noeuds.sh
# Description : Surveille les nœuds d'une grappe Docker Swarm depuis un
#               gestionnaire : nœuds perdus, isolés, et marge avant la perte du
#               quorum des gestionnaires
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_docker_swarm_noeuds.sh [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Swarm garde ses services en marche sans quorum, mais plus rien ne peut être
# déployé, réparé ni même listé. Avec trois gestionnaires, la perte du premier
# est sans effet visible : c'est le moment d'agir.
#
# Droits : groupe docker, ou exécution par sudo
#
# Contrôles :
#   - nœud injoignable (Down ou Unknown) → WARNING ; gestionnaire injoignable →
#     CRITICAL si le suivant fait perdre le quorum
#   - quorum perdu → CRITICAL
#   - nœud en pause ou vidé (drain) → compté
#   - nombre pair de gestionnaires → signalé : il n'apporte aucune tolérance de
#     plus
#   - certificats du nœud interrogé expirant dans moins de 7 jours → WARNING,
#     si leur lecture est permise
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Ignorer un nœud d'essai :
#   ./check_docker_swarm_noeuds.sh -E '^essai'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_docker_swarm_noeuds]=/usr/lib/nagios/plugins/check_docker_swarm_noeuds.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exclusion=""
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des nœuds à ignorer
  -t  Délai maximum par lecture en secondes (défaut 20)
AIDE
}

while getopts "E:t:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in docker jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Nœuds Swarm"
etat=$OK
problemes=()
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge le démon Docker et range la réponse dans la variable nommée $1 ;
# ensuite : arguments de docker. Appelée hors sous-shell pour que ses exit
# terminent la sonde
lire_docker() {
    local contenu_lu retour_lu
    contenu_lu=$(timeout "$delai" docker "${@:2}" 2>&1)
    retour_lu=$?
    if (( retour_lu == 0 )); then
        printf -v "$1" '%s' "$contenu_lu"
        return 0
    fi
    (( retour_lu == 124 )) && { echo "CRITICAL - ${prefixe} : démon Docker sans réponse en ${delai} s"; exit $CRITICAL; }
    contenu_lu=$(tail -1 <<< "$contenu_lu" | tr '|' '/' | cut -c1-160)
    case $contenu_lu in
        *"permission denied"*) echo "UNKNOWN - ${prefixe} : $(id -un) n'a pas accès au démon Docker (groupe docker ou sudo)"; exit $UNKNOWN ;;
        *"annot connect"*|*"failed to connect"*) echo "CRITICAL - ${prefixe} : démon Docker arrêté ou injoignable"; exit $CRITICAL ;;
    esac
    echo "UNKNOWN - ${prefixe} : docker $2 a échoué (${contenu_lu})"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

lire_docker role info --format '{{.Swarm.LocalNodeState}}{{"\t"}}{{.Swarm.ControlAvailable}}{{"\t"}}{{.Swarm.Error}}'
IFS=$'\t' read -r participation gestionnaire erreur <<< "$role"
[[ "$participation" == "inactive" ]] && { echo "UNKNOWN - ${prefixe} : cette machine n'appartient à aucune grappe"; exit $UNKNOWN; }
if ! sortie=$(timeout "$delai" docker node ls --format '{{json .}}' 2>&1); then
    if grep -qiE 'does not have a leader|quorum|deadline exceeded' <<< "${sortie} ${erreur}"; then echo "CRITICAL - ${prefixe} : quorum des gestionnaires perdu, la grappe n'est plus pilotable"; exit $CRITICAL; fi
    [[ "$gestionnaire" == "true" ]] || { echo "UNKNOWN - ${prefixe} : cette machine n'est pas gestionnaire (état ${participation}), lancer la sonde sur un gestionnaire"; exit $UNKNOWN; }
    echo "CRITICAL - ${prefixe} : grappe illisible ($(tail -1 <<< "$sortie" | tr '|' '/' | cut -c1-140))"; exit $CRITICAL
fi
total=0; prets=0; isoles=0; gestionnaires=0; joignables=0
while IFS="$SEP" read -r nom statut disponibilite role_gestion; do
    [[ -z "$nom" ]] && continue
    if [[ -n "$role_gestion" ]]; then
        gestionnaires=$((gestionnaires + 1))
        [[ "$role_gestion" == "Unreachable" ]] || joignables=$((joignables + 1))
    fi
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    [[ "$disponibilite" == "Active" ]] || isoles=$((isoles + 1))
    if [[ "$statut" == "Ready" ]]; then prets=$((prets + 1)); else signaler $WARNING "nœud ${nom} ${statut}"; fi
done < <(jq -r '[.Hostname, .Status, .Availability, (.ManagerStatus // "")] | join("\u001f")' <<< "$sortie")
wait $! || lecture_ratee
majorite=$((gestionnaires / 2 + 1)); marge=$((joignables - majorite))
if (( joignables < gestionnaires )); then
    if (( marge < 0 )); then signaler $CRITICAL "quorum perdu : ${joignables} gestionnaire(s) joignable(s) sur ${gestionnaires}"
    elif (( marge == 0 )); then signaler $CRITICAL "${joignables} gestionnaire(s) joignable(s) sur ${gestionnaires} : la prochaine perte bloque la grappe"
    else signaler $WARNING "${joignables} gestionnaire(s) joignable(s) sur ${gestionnaires}"; fi
fi
certificat=/var/lib/docker/swarm/certificates/swarm-node.crt
if [[ -r "$certificat" ]] && command -v openssl >/dev/null 2>&1; then
    openssl x509 -noout -checkend 604800 -in "$certificat" >/dev/null 2>&1 || signaler $WARNING "certificat du nœud expiré ou expirant dans moins de 7 jours"
fi
mesure noeuds "$total"
mesure noeuds_prets "$prets"
mesure noeuds_isoles "$isoles"
mesure gestionnaires_joignables "$joignables"
mesure marge_quorum "$marge"
conclure "${prets} nœud(s) prêt(s) sur ${total} dont ${isoles} isolé(s), ${gestionnaires} gestionnaire(s), $( (( marge > 0 )) && echo "${marge} perte(s) tolérée(s)" || echo "aucune perte tolérée")$( (( gestionnaires % 2 == 0 )) && echo ", nombre pair de gestionnaires")"
