#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pacemaker.sh
# Description : Supervise une grappe Pacemaker : quorum, nœuds hors ligne ou en
#               veille, ressources arrêtées, en échec ou bloquées, isolement
#               (STONITH) désactivé
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_pacemaker.sh [-E <valeur>] [-S] [-M] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une grappe à deux nœuds dont l'un est resté en veille après une intervention
# fonctionne très bien, jusqu'à la panne de l'autre. Une ressource déplacée à
# la main garde aussi une contrainte qui l'empêchera de revenir.
#
# Droits : root, donc sudo dans la commande NRPE ; ou appartenance au groupe
# haclient
#
# Contrôles :
#   - pas de quorum, nœud hors ligne ou à l'état incertain → CRITICAL
#   - ressource en échec, bloquée ou arrêtée alors qu'elle devrait tourner →
#     CRITICAL
#   - nœud en veille, mode maintenance, échecs passés non effacés → WARNING
#   - isolement désactivé (stonith-enabled=false) → WARNING, sauf avec -S
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Grappe sans isolement, assumé :
#   ./check_pacemaker.sh -S -E '^test_'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_pacemaker]=/usr/bin/sudo /usr/lib/nagios/plugins/check_pacemaker.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exclusion=""
sans_isolement=0
maintenance_ok=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -E  Expression régulière des ressources à ignorer
  -S  Ne pas signaler l'isolement désactivé
  -M  Mode maintenance accepté
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "E:SMt:h" opt; do
    case $opt in
        E) exclusion="$OPTARG" ;;
        S) sans_isolement=1 ;;
        M) maintenance_ok=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in crm_mon xmllint timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Pacemaker"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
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

exiger_root
systemctl is-active --quiet pacemaker || { signaler $CRITICAL "service pacemaker arrêté sur ce nœud"; conclure ""; }
executer rapport crm_mon --output-as=xml -1 -r -f
xmllint --noout - <<< "$rapport" 2>/dev/null || { echo "UNKNOWN - ${prefixe} : réponse de crm_mon illisible"; exit $UNKNOWN; }
# Valeur d'une expression XPath sur le rapport
lire_xml() { xmllint --xpath "string($1)" - <<< "$rapport" 2>/dev/null; }
# Attribut $2 de chaque élément $1, un par ligne
lister_xml() { xmllint --xpath "$1/@$2" - <<< "$rapport" 2>/dev/null | grep -oE '"[^"]*"' | tr -d '"' | sort -u; }
[[ "$(lire_xml 'count(//summary)')" == "1" ]] || { echo "UNKNOWN - ${prefixe} : résumé absent du rapport"; exit $UNKNOWN; }
[[ "$(lire_xml '//summary/current_dc/@with_quorum')" == "true" ]] || signaler $CRITICAL "grappe sans quorum"
noeuds=$(lire_xml 'count(//nodes/node)')
while read -r n; do [[ -n "$n" ]] && signaler $CRITICAL "nœud ${n} hors ligne"; done < <(lister_xml '//nodes/node[@online="false"]' name)
while read -r n; do [[ -n "$n" ]] && signaler $CRITICAL "nœud ${n} à l'état incertain, isolement attendu"; done < <(lister_xml '//nodes/node[@unclean="true"]' name)
while read -r n; do [[ -n "$n" ]] && signaler $WARNING "nœud ${n} en veille"; done < <(lister_xml '//nodes/node[@standby="true"]' name)
(( maintenance_ok == 0 )) && [[ "$(lire_xml '//cluster_options/@maintenance-mode')" == "true" || "$(lire_xml 'count(//nodes/node[@maintenance="true"])')" != "0" ]] && signaler $WARNING "mode maintenance : les ressources ne sont plus surveillées"
(( sans_isolement == 0 )) && [[ "$(lire_xml '//cluster_options/@stonith-enabled')" == "false" ]] && signaler $WARNING "isolement désactivé : un nœud muet peut corrompre les données"
ressources=0; arretees=0
while read -r r; do
    [[ -z "$r" ]] && continue
    [[ -n "$exclusion" && "$r" =~ $exclusion ]] && continue
    ressources=$((ressources + 1)); chemin="//resources//resource[@id=\"${r}\"]"
    if [[ "$(lire_xml "count(${chemin}[@blocked=\"true\"])")" != "0" ]]; then signaler $CRITICAL "ressource ${r} bloquée"; continue; fi
    if [[ "$(lire_xml "count(${chemin}[@failed=\"true\"])")" != "0" ]]; then signaler $CRITICAL "ressource ${r} en échec"; continue; fi
    [[ "$(lire_xml "count(${chemin}[@active=\"true\"])")" != "0" ]] && continue
    arretees=$((arretees + 1))
    # Arrêt demandé par l'administrateur (target-role) : pas une panne
    if [[ "$(lire_xml "${chemin}/@target_role")" == "Stopped" ]]; then signaler $WARNING "ressource ${r} arrêtée à la demande"; else signaler $CRITICAL "ressource ${r} arrêtée"; fi
done < <(lister_xml '//resources//resource' id)
echecs=$(lire_xml 'count(//node_history//resource_history[@fail-count > 0])')
(( ${echecs:-0} > 0 )) && signaler $WARNING "${echecs} compteur(s) d'échec non effacé(s) (pcs resource cleanup) : $(lister_xml '//node_history//resource_history[@fail-count > 0]' id | paste -sd, | cut -c1-100)"
mesure noeuds "$noeuds"
mesure ressources "$ressources"
mesure ressources_arretees "$arretees"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${noeuds} nœud(s) en ligne avec quorum, ${ressources} ressource(s) actives"
