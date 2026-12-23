#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_opensips.sh
# Description : Surveille un serveur OpenSIPS : destinations du répartiteur,
#               comptes enregistrés chez l'opérateur, charge et mémoires
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_opensips.sh [-w <n>] [-c <n>] [-u <n>] [-U <n>]
#               [-f <valeur>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand tous les processus SIP sont occupés, OpenSIPS laisse les messages dans
# la file du système et les téléphones réessaient : la charge interne le
# montre, pas celle de la machine.
#
# Le compte doit pouvoir écrire dans la file /run/opensips/opensips_fifo.
#
# Contrôles :
#   - OpenSIPS injoignable → CRITICAL
#   - Groupe du répartiteur (dispatcher) sans destination active → CRITICAL ;
#     une destination en panne → WARNING
#   - Compte refusé ou sans réponse chez l'opérateur (uac_registrant) →
#     CRITICAL ; enregistrement en cours → WARNING
#   - Mémoire partagée, mémoire privée la plus remplie et charge interne
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Réglages propres à la supervision :
#   ./check_opensips.sh -f /etc/centreon/opensips-cli.cfg
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_opensips]=/usr/lib/nagios/plugins/check_opensips.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

mem_warn=80
mem_crit=92
charge_warn=70
charge_crit=90
reglages=""
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Mémoire d'OpenSIPS en %, WARNING (défaut 80)
  -c  Mémoire d'OpenSIPS en %, CRITICAL (défaut 92)
  -u  Charge des processus sur une minute en %, WARNING (défaut 70)
  -U  Charge des processus sur une minute en %, CRITICAL (défaut 90)
  -f  Fichier de réglages d'opensips-cli (défaut : le sien)
  -E  Expression régulière des destinations à ignorer, « groupe/adresse »
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:c:u:U:f:E:t:h" opt; do
    case $opt in
        w) mem_warn="$OPTARG" ;;
        c) mem_crit="$OPTARG" ;;
        u) charge_warn="$OPTARG" ;;
        U) charge_crit="$OPTARG" ;;
        f) reglages="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in mem_warn mem_crit charge_warn charge_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in opensips-cli jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="OpenSIPS"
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
[[ -n "$reglages" ]] && options=(-f "$reglages")
# Range la réponse d'opensips-cli dans la variable nommée $1 ; rend 1 si le
# module qui fournit la commande n'est pas chargé
demander() {
    local texte_lu
    codes_admis='[0-9]+' executer texte_lu opensips-cli "${options[@]}" -x mi "${@:2}"
    jq -e 'type == "object"' <<< "$texte_lu" >/dev/null 2>&1 && { printf -v "$1" '%s' "$texte_lu"; return 0; }
    texte_lu=$(printf '%s %s' "$texte_lu" "$(tail -1 "$journal_erreurs")" | sed $'s/\033\\[[0-9;]*m//g' | tr '\n|' ' /')
    case $texte_lu in
        *"no command"*|*"not found"*) return 1 ;;
        *"ermission denied"*|*"no access"*) echo "UNKNOWN - ${prefixe} : file de commande interdite à $(id -un)"; exit $UNKNOWN ;;
    esac
    echo "CRITICAL - ${prefixe} : injoignable (${texte_lu:0:140})"
    exit $CRITICAL
}
demander compteurs get_statistics shmem: pkmem: load: dialog: usrloc: || lecture_ratee
IFS="$SEP" read -r part pire processus charge appels inscrits < <(jq -r '. as $s
    | def arrondi: . * 10 | round / 10 | tostring;
    ([to_entries[] | select(.key | test("^pkmem:[0-9]+-real_used_size$")) | (.key | capture("pkmem:(?<n>[0-9]+)-").n) as $n | {n: $n, p: (.value * 100 / ($s["pkmem:" + $n + "-total_size"] // 1))}] | max_by(.p)) as $m
    | [(."shmem:real_used_size" * 100 / ."shmem:total_size" | arrondi), ($m.p // 0 | arrondi), ($m.n // ""), (."load:load1m" // "" | tostring), (."dialog:active_dialogs" // "" | tostring), (."usrloc:registered_users" // "" | tostring)] | join("\u001f")' <<< "$compteurs")
wait $! || lecture_ratee
[[ "$part" =~ ^[0-9.]+$ ]] || lecture_ratee
comparer "$part" "$mem_warn" "$mem_crit" "mémoire partagée à ${part} %"
comparer "$pire" "$mem_warn" "$mem_crit" "mémoire privée à ${pire} % (processus ${processus})"
mesure memoire_partagee "$part" % "$mem_warn" "$mem_crit"
mesure memoire_privee "$pire" % "$mem_warn" "$mem_crit"
texte="mémoire partagée à ${part} %"
if [[ -n "$charge" ]]; then
    comparer "$charge" "$charge_warn" "$charge_crit" "processus SIP occupés à ${charge} %"
    mesure charge "$charge" % "$charge_warn" "$charge_crit"
    texte+=", charge ${charge} %"
fi
if demander repartiteur ds_list; then
    actives=0; destinations=0
    while IFS="$SEP" read -r groupe lues vivantes mortes; do
        [[ -z "$groupe" ]] && continue
        actives=$((actives + vivantes)); destinations=$((destinations + lues))
        if (( vivantes == 0 )); then signaler $CRITICAL "groupe ${groupe} : aucune destination active${mortes:+ (${mortes})}"
        elif [[ -n "$mortes" ]]; then signaler $WARNING "groupe ${groupe} : destination en panne (${mortes})"; fi
    done < <(jq -r --arg e "$exclusion" '(if .PARTITIONS then .PARTITIONS[] else . end) | (.name // "default") as $p | .SETS[]?
        | ((if $p == "default" then "" else $p + ":" end) + (.id | tostring)) as $g
        | [.Destinations[]? | select($e == "" or ($g + "/" + .URI | test($e) | not))] as $d | select(($d | length) > 0)
        # « Inactive » se règle à la main ; une panne détectée donne « Probing »
        | [$g, ($d | length | tostring), ([$d[] | select(.state == "Active")] | length | tostring), ([$d[] | select(.state == "Probing") | .URI] | join(", "))] | join("\u001f")' <<< "$repartiteur")
    wait $! || lecture_ratee
    mesure destinations "$destinations"
    mesure destinations_actives "$actives"
    texte+=", ${actives} destination(s) active(s) sur ${destinations}"
fi
if demander comptes reg_list; then
    enregistres=0
    while IFS="$SEP" read -r compte situation; do
        [[ -z "$compte" ]] && continue
        case $situation in
            REGISTERED_STATE) enregistres=$((enregistres + 1)) ;;
            NOT_REGISTERED_STATE|REGISTERING_STATE|AUTHENTICATING*|UNREGISTERING_STATE) signaler $WARNING "compte ${compte} : enregistrement en cours" ;;
            WRONG_CREDENTIALS_STATE) signaler $CRITICAL "compte ${compte} refusé par l'opérateur : identifiants" ;;
            *) signaler $CRITICAL "compte ${compte} non enregistré (${situation%_STATE})" ;;
        esac
    done < <(jq -r '.Records[]? | select(.enabled != "no") | [.AOR, .state] | map(tostring) | join("\u001f")' <<< "$comptes")
    wait $! || lecture_ratee
    mesure comptes_enregistres "$enregistres"
    texte+=", ${enregistres} compte(s) enregistré(s)"
fi
[[ -n "$appels" ]] && { mesure appels "$appels"; texte+=", ${appels} appel(s)"; }
[[ -n "$inscrits" ]] && { mesure inscrits "$inscrits"; texte+=", ${inscrits} inscrit(s)"; }
conclure "$texte"
