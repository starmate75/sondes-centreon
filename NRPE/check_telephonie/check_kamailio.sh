#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kamailio.sh
# Description : Surveille un serveur Kamailio : destinations du répartiteur,
#               mémoires partagée et privée, inscrits et dialogues
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_kamailio.sh [-w <n>] [-c <n>] [-s <valeur>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Kamailio réserve sa mémoire au démarrage et n'en demande plus au système. Une
# fois pleine, il refuse les appels alors que la machine a de la mémoire libre.
#
# Le compte doit pouvoir écrire dans la prise /run/kamailio/kamailio_ctl
# (groupe kamailio).
#
# Contrôles :
#   - Kamailio injoignable → CRITICAL
#   - Groupe du répartiteur (dispatcher) sans destination active → CRITICAL ;
#     une destination en panne → WARNING
#   - Destination désactivée à la main → rien
#   - Mémoire partagée, et mémoire privée du processus le plus rempli
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Prise placée ailleurs :
#   ./check_kamailio.sh -s unix:/run/kamailio-sbc/kamailio_ctl
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kamailio]=/usr/lib/nagios/plugins/check_kamailio.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

mem_warn=80
mem_crit=92
prise=""
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Mémoire de Kamailio en %, WARNING (défaut 80)
  -c  Mémoire de Kamailio en %, CRITICAL (défaut 92)
  -s  Prise de contrôle (défaut : celle de kamcmd)
  -E  Expression régulière des destinations à ignorer, « groupe/adresse »
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:s:E:t:h" opt; do
    case $opt in
        w) mem_warn="$OPTARG" ;;
        c) mem_crit="$OPTARG" ;;
        s) prise="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in mem_warn mem_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v kamcmd >/dev/null 2>&1 || { echo "UNKNOWN - kamcmd introuvable"; exit $UNKNOWN; }

prefixe="Kamailio"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), authentification exigée"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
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
    perfdata+="'${1//[\'=|]/_}'=$2${3:-};${4:-};${5:-};0 "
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

options=()
[[ -n "$prise" ]] && options=(-s "$prise")
# Range la réponse de kamcmd dans la variable nommée $1 ; rend 1 si le module
# qui fournit la commande n'est pas chargé
demander() {
    local texte_lu
    codes_admis='[0-9]+' executer texte_lu kamcmd "${options[@]}" "${@:2}"
    [[ -z "$texte_lu" ]] && texte_lu=$(tail -1 "$journal_erreurs")
    case $texte_lu in
        *"not found"*) return 1 ;;
        *"ermission denied"*) echo "UNKNOWN - ${prefixe} : prise de contrôle interdite à $(id -un)"; exit $UNKNOWN ;;
        *ERROR*|*"error:"*|"") echo "CRITICAL - ${prefixe} : injoignable ($(tr '\n|' ' /' <<< "$texte_lu" | cut -c1-140))"; exit $CRITICAL ;;
    esac
    printf -v "$1" '%s' "$texte_lu"
}
demander partagee core.shmmem || lecture_ratee
read -r total utilisee <<< "$(awk '$1 == "total:" { t = $2 } $1 == "real_used:" { u = $2 } END { print t, u }' <<< "$partagee")"
[[ "$total" =~ ^[0-9]+$ && "$utilisee" =~ ^[0-9]+$ ]] || lecture_ratee
part=$(pourcent "$utilisee" "$total")
comparer "$part" "$mem_warn" "$mem_crit" "mémoire partagée à ${part} %"
mesure memoire_partagee "$part" % "$mem_warn" "$mem_crit"

if demander privee pkg.stats; then
    IFS="$SEP" read -r pire role < <(awk -v s="$SEP" '$1 == "real_used:" { u = $2 } $1 == "total_size:" { t = $2 } $1 == "desc:" { sub(/^[ \t]*desc: */, ""); if (t > 0 && 100 * u / t >= m) { m = 100 * u / t; r = $0 } } END { printf "%.1f%s%s\n", m, s, r }' <<< "$privee")
    comparer "$pire" "$mem_warn" "$mem_crit" "mémoire privée à ${pire} % (${role})"
    mesure memoire_privee "$pire" % "$mem_warn" "$mem_crit"
fi

texte="mémoire partagée à ${part} %"
if demander repartiteur dispatcher.list; then
    groupes=0; actives=0; destinations=0
    while IFS="$SEP" read -r groupe vivantes pannes lues mortes; do
        [[ -z "$groupe" ]] && continue
        groupes=$((groupes + 1)); actives=$((actives + vivantes)); destinations=$((destinations + lues))
        if (( vivantes == 0 )); then signaler $CRITICAL "groupe ${groupe} : aucune destination active${mortes:+ (${mortes})}"
        elif (( pannes > 0 )); then signaler $WARNING "groupe ${groupe} : destination en panne (${mortes})"; fi
    done < <(awk '$1 == "ID:" { g = $2 } $1 == "URI:" { u = $2 } $1 == "FLAGS:" { print g, u, $2 }' <<< "$repartiteur" | while read -r groupe adresse drapeaux; do
        [[ -n "$exclusion" && "${groupe}/${adresse}" =~ $exclusion ]] || echo "$groupe $adresse $drapeaux"
    done | awk -v s="$SEP" '{ if (!($1 in n)) { ordre[++k] = $1; m[$1] = "" } n[$1]++
        # A et T reçoivent des appels ; I est en panne, D désactivée à la main
        if ($3 ~ /^[AT]/) v[$1]++; else if ($3 ~ /^I/) { p[$1]++; m[$1] = m[$1] (m[$1] == "" ? "" : ", ") $2 } }
        END { for (i = 1; i <= k; i++) { g = ordre[i]; print g s v[g] + 0 s p[g] + 0 s n[g] s m[g] } }')
    mesure destinations "$destinations"
    mesure destinations_actives "$actives"
    texte+=", ${actives} destination(s) active(s) sur ${destinations} en ${groupes} groupe(s)"
fi
if demander compteurs stats.get_statistics usrloc: dialog:; then
    inscrits=$(awk '$1 == "usrloc:registered_users" { print $3 }' <<< "$compteurs")
    dialogues=$(awk '$1 == "dialog:active_dialogs" { print $3 }' <<< "$compteurs")
    [[ -n "$inscrits" ]] && { mesure inscrits "$inscrits"; texte+=", ${inscrits} inscrit(s)"; }
    [[ -n "$dialogues" ]] && { mesure appels "$dialogues"; texte+=", ${dialogues} appel(s)"; }
fi
conclure "$texte"
