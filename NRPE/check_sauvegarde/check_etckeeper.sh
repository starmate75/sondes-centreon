#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_etckeeper.sh
# Description : Vérifie qu'etckeeper suit bien /etc : dépôt présent,
#               modifications non enregistrées depuis longtemps et copie
#               distante à jour
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_etckeeper.sh [-w <n>] [-D] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# etckeeper enregistre /etc avant et après chaque installation, et une fois par
# jour si la tâche est active. Quand un enregistrement échoue, un fichier de
# verrou suffit à tout bloquer, et l'historique s'arrête sans un mot. La copie
# distante est comparée à son dernier état connu, sans accès au réseau.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - /etc non suivi → CRITICAL
#   - modifications en attente depuis plus de -w heures (défaut 48) → WARNING,
#     avec les fichiers
#   - verrou git abandonné → CRITICAL
#   - avec -D, enregistrements non poussés → WARNING ; aucun dépôt distant →
#     CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Historique poussé sur un serveur git :
#   ./check_etckeeper.sh -D
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_etckeeper]=/usr/bin/sudo /usr/lib/nagios/plugins/check_etckeeper.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

seuil_warning=48
distant=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Âge des modifications non enregistrées avant WARNING, en heures (défaut
      48)
  -D  Exiger que les enregistrements soient poussés vers le dépôt distant
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "w:Dt:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        D) distant=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in git timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="etckeeper"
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
[[ -d /etc/.git ]] || { signaler $CRITICAL "/etc n'est pas suivi (etckeeper init)"; conclure ""; }
depot=(git -c safe.directory=/etc -C /etc)
[[ -e /etc/.git/index.lock ]] && ! pgrep -x git >/dev/null && signaler $CRITICAL "verrou abandonné (/etc/.git/index.lock) : plus rien ne s'enregistre"
executer attente "${depot[@]}" status --porcelain --untracked-files=normal
nombre=$(grep -c . <<< "$attente"); vieux_h=0
if (( nombre > 0 )); then
    # La plus ancienne des modifications en attente, un fichier supprimé n'ayant plus de date
    ancien=$(cut -c4- <<< "$attente" | sed 's/^.* -> //;s/^"//;s/"$//' | while IFS= read -r f; do stat -c %Y "/etc/${f}" 2>/dev/null; done | sort -n | head -n 1)
    [[ -n "$ancien" ]] && vieux_h=$(( ($(date +%s) - ancien) / 3600 ))
    comparer "$vieux_h" "$seuil_warning" "" "${nombre} modification(s) non enregistrée(s), la plus ancienne il y a $(duree $((vieux_h * 3600))) : $(cut -c4- <<< "$attente" | head -n 4 | paste -sd, | sed 's/,/, /g')"
fi
dernier=$("${depot[@]}" log -1 --format=%ct 2>/dev/null); [[ -n "$dernier" ]] || { signaler $CRITICAL "aucun enregistrement"; conclure ""; }
age_j=$(( ($(date +%s) - dernier) / 86400 )); a_pousser=0
if (( distant == 1 )); then
    if [[ -z "$("${depot[@]}" remote)" ]]; then signaler $CRITICAL "aucun dépôt distant"
    else a_pousser=$("${depot[@]}" log --oneline HEAD --not --remotes 2>/dev/null | grep -c .); (( a_pousser > 0 )) && signaler $WARNING "${a_pousser} enregistrement(s) non poussé(s)"; fi
fi
mesure modifications_en_attente "$nombre"
mesure age_modifications "$vieux_h" "h" "$seuil_warning"
mesure age_dernier_enregistrement "$age_j" "j"
(( distant == 1 )) && mesure a_pousser "$a_pousser" "" 1
conclure "/etc suivi, ${nombre} modification(s) en attente, dernier enregistrement il y a ${age_j} j"
