#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_crowdsec.sh
# Description : Surveille CrowdSec : moteur joignable, journaux réellement
#               compris, filtre qui applique les bannissements et décisions en
#               cours
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_crowdsec.sh [-B] [-a <n>] [-w <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# CrowdSec détecte, mais ne bloque rien lui-même : sans filtre (bouncer)
# branché sur le pare-feu ou le serveur web, il se contente de noter. Et un
# journal dont le format n'est pas reconnu est lu sans rien y voir, ce que
# l'état du service ne dit pas.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - service arrêté ou API locale injoignable → CRITICAL
#   - aucun filtre, ou filtre muet depuis plus de -a minutes (défaut 10) →
#     CRITICAL, sauf avec -B
#   - aucune ligne comprise, toutes sources confondues → WARNING
#   - bannissements locaux ≥ -w (facultatif)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur d'API centralisé ailleurs :
#   ./check_crowdsec.sh -B
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_crowdsec]=/usr/bin/sudo /usr/lib/nagios/plugins/check_crowdsec.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

sans_filtre=0
age=10
seuil_warning=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -B  Ne pas exiger de filtre (bouncer) enregistré sur cette machine
  -a  Silence d'un filtre avant CRITICAL, en minutes (défaut 10)
  -w  Bannissements décidés localement avant WARNING (facultatif)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "Ba:w:t:h" opt; do
    case $opt in
        B) sans_filtre=1 ;;
        a) age="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age seuil_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in cscli jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="CrowdSec"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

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

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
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
systemctl is-active --quiet crowdsec || { signaler $CRITICAL "service crowdsec arrêté"; conclure ""; }
timeout "$delai" cscli lapi status >/dev/null 2>&1 || signaler $CRITICAL "API locale injoignable (cscli lapi status)"
executer brut cscli metrics -o json
lues=0; comprises=0; sourds=""
while IFS="$SEP" read -r source n p; do
    [[ -z "$source" ]] && continue
    lues=$((lues + n)); comprises=$((comprises + p))
    (( n >= 100 && p == 0 )) && sourds+="${sourds:+, }${source#file:}"
done < <(jq -rs '.[] | (.acquisition // .) | to_entries[] | select(.value | type == "object" and has("reads")) | [.key, (.value.reads // 0), (.value.parsed // 0)] | map(tostring) | join("\u001f")' <<< "$brut" 2>/dev/null)
wait $! || lecture_ratee
# Une source muette parmi d'autres est courante (journal général) ; toutes, c'est un analyseur manquant
(( lues >= 100 && comprises == 0 )) && signaler $WARNING "aucune ligne comprise dans ${sourds} (cscli explain)"
(( lues == 0 )) && signaler $WARNING "aucune ligne de journal lue"
executer filtres cscli bouncers list -o json
actifs=0; muets=""
while IFS="$SEP" read -r nom revoque vu; do
    [[ -z "$nom" || "$revoque" == "true" ]] && continue
    age_m=$(( ($(date +%s) - $(date -d "${vu:-1970-01-01}" +%s 2>/dev/null || echo 0)) / 60 ))
    if (( age_m >= ${age%.*} )); then muets+="${muets:+, }${nom}"; else actifs=$((actifs + 1)); fi
done < <(jq -r '.[]? | [.name, (.revoked // false), (.last_pull // "")] | map(tostring) | join("\u001f")' <<< "$filtres")
wait $! || lecture_ratee
if (( sans_filtre == 0 )); then
    [[ -n "$muets" ]] && signaler $CRITICAL "filtre(s) muet(s) depuis plus de ${age} min : ${muets}"
    (( actifs == 0 )) && [[ -z "$muets" ]] && signaler $CRITICAL "aucun filtre (bouncer) : les attaques sont vues, pas bloquées"
fi
executer decisions cscli decisions list -o json
locales=$(jq '[.[]?.decisions[]?] | length' <<< "$decisions" 2>/dev/null)
comparer "${locales:-0}" "$seuil_warning" "" "${locales:-0} bannissement(s) décidé(s) ici"
mesure lignes_lues "$lues"
mesure lignes_comprises "$comprises"
mesure filtres_actifs "$actifs"
mesure bannissements_locaux "${locales:-0}" "" "$seuil_warning"
conclure "moteur actif, ${actifs} filtre(s), ${comprises} ligne(s) comprises sur ${lues}, ${locales:-0} bannissement(s) local(aux)${sourds:+ ; rien de reconnu dans ${sourds}}"
