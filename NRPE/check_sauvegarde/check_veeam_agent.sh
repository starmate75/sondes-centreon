#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_veeam_agent.sh
# Description : Contrôle Veeam Agent pour Linux sur la machine elle-même :
#               résultat et âge de la dernière session de chaque tâche, licence
#               et module
# Version     : 1.1
# Modif       : 1.1 : tableau des états renommé, il masquait une variable
# Usage       : ./check_veeam_agent.sh [-j <valeur>] [-w <n>] [-c <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agent autonome ne remonte nulle part : sans serveur Veeam pour le gérer,
# ses échecs restent dans son menu en mode texte. Sa panne la plus commune suit
# une mise à jour du noyau, quand le module veeamsnap ou blksnap n'a pas été
# recompilé. Un serveur Veeam Backup se suit avec check_veeam_api.sh.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - dernière session en échec → CRITICAL ; en avertissement → WARNING
#   - dernière session réussie plus vieille que -w / -c heures (défaut 26 /
#     50), ou aucune → CRITICAL
#   - service veeamservice arrêté → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tâche hebdomadaire :
#   ./check_veeam_agent.sh -j '^Hebdo' -w 170 -c 340
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_veeam_agent]=/usr/bin/sudo /usr/lib/nagios/plugins/check_veeam_agent.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

taches=""
seuil_warning=26
seuil_critical=50
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -j  Expression régulière des tâches à surveiller (défaut : toutes)
  -w  Âge de la dernière session réussie avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière session réussie avant CRITICAL, en heures (défaut 50)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "j:w:c:t:h" opt; do
    case $opt in
        j) taches="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in veeamconfig timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Veeam Agent"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a etats=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${etats[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

exiger_root
systemctl is-active --quiet veeamservice || { signaler $CRITICAL "service veeamservice arrêté"; conclure ""; }
executer travaux veeamconfig job list
executer sessions veeamconfig session list
# Tableaux à colonnes alignées : le nom, premier champ, se lit jusqu'à deux espaces
noms=$(awk 'NR > 1 && NF > 2 && !/^Total/ { sub(/  +.*/, ""); print }' <<< "$travaux")
[[ -n "$taches" ]] && noms=$(grep -E -- "$taches" <<< "$noms")
[[ -n "$noms" ]] || { signaler $CRITICAL "aucune tâche${taches:+ ne correspond à ${taches}}"; conclure ""; }
total=0; doyen=0
while IFS= read -r nom; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1))
    # Nom, genre, identifiant, état, début, fin : les deux dates suivent l'état
    siennes=$(NOM="$nom" awk 'index($0, ENVIRON["NOM"] "  ") == 1' <<< "$sessions" | sed -nE 's/.*\{[0-9a-f-]+\} +([A-Za-z]+) +([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}).*/\2 \1/p' | sort)
    [[ -n "$siennes" ]] || { signaler $CRITICAL "${nom} : jamais exécutée"; continue; }
    dernier=$(tail -n 1 <<< "$siennes" | awk '{ print $3 }'); [[ "$dernier" == "Running" ]] && dernier=$(tail -n 2 <<< "$siennes" | head -n 1 | awk '{ print $3 }')
    case $dernier in Success|Running) ;; Warning) signaler $WARNING "${nom} : dernière session avec avertissement" ;; *) signaler $CRITICAL "${nom} : dernière session en échec (${dernier})" ;; esac
    reussie=$(grep -E ' (Success|Warning)$' <<< "$siennes" | tail -n 1 | cut -d' ' -f1,2)
    [[ -n "$reussie" ]] || { signaler $CRITICAL "${nom} : aucune session réussie"; continue; }
    age_h=$(( ($(date +%s) - $(date -d "$reussie" +%s)) / 3600 )); (( age_h > doyen )) && doyen=$age_h
    comparer "$age_h" "$seuil_warning" "$seuil_critical" "${nom} : dernière réussite il y a $(duree $((age_h * 3600)))"
done <<< "$noms"
grep -qE '^(veeamsnap|blksnap|veeamblksnap|bdevfilter) ' /proc/modules || suite=", module d'instantané non chargé"
mesure taches "$total"
mesure age_maximal "$doyen" "h" "$seuil_warning" "$seuil_critical"
conclure "${total} tâche(s) réussies, la plus ancienne il y a ${doyen} h${suite:-}"
