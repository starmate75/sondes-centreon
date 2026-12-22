#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_duplicity.sh
# Description : Contrôle une sauvegarde Duplicity : âge de la dernière
#               incrémentale et de la dernière complète, longueur de la chaîne
#               et restes de sauvegardes interrompues
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_duplicity.sh [-u <valeur>] [-w <n>] [-c <n>] [-F <n>]
#               [-n <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une incrémentale Duplicity ne vaut rien seule : pour restaurer, il faut
# relire toute la chaîne depuis la complète. Un seul fichier abîmé il y a
# cinquante jours, et tout ce qui a suivi est perdu. D'où le seuil sur la
# longueur.
#
# Droits : root, donc sudo dans la commande NRPE ; ou le compte qui lance les
# sauvegardes
#
# Contrôles :
#   - dernière sauvegarde plus vieille que -w / -c heures (défaut 26 / 50)
#   - dernière complète plus vieille que -F jours (défaut 35) → WARNING
#   - chaîne de plus de -n sauvegardes (défaut 60) → WARNING
#   - sauvegarde interrompue ou fichiers orphelins → WARNING (duplicity
#     cleanup)
#
# Fichier d'identifiants (-C, défaut /etc/centreon/duplicity_credentials.conf ;
# facultatif) :
#   PASSPHRASE="phrase secrète GPG"
#   FTP_PASSWORD="mot de passe de la destination"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Destination SFTP :
#   ./check_duplicity.sh -u sftp://sauvegarde@srv-exemple/donnees -t 50
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_duplicity]=/usr/bin/sudo /usr/lib/nagios/plugins/check_duplicity.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

cible=""
seuil_warning=26
seuil_critical=50
complete=35
longueur=60
fichier_creds="/etc/centreon/duplicity_credentials.conf"
delai=30
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Adresse de la destination, telle que passée à duplicity (obligatoire)
  -w  Âge de la dernière sauvegarde avant WARNING, en heures (défaut 26)
  -c  Âge de la dernière sauvegarde avant CRITICAL, en heures (défaut 50)
  -F  Âge de la dernière sauvegarde complète avant WARNING, en jours (défaut
      35)
  -n  Nombre de sauvegardes dans la chaîne avant WARNING (défaut 60)
  -C  Fichier d'identifiants (défaut /etc/centreon/duplicity_credentials.conf)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "u:w:c:F:n:C:t:h" opt; do
    case $opt in
        u) cible="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) complete="$OPTARG" ;;
        n) longueur="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical complete longueur delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in duplicity timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

prefixe="Duplicity"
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
[[ -n "$cible" ]] || { echo "UNKNOWN - ${prefixe} : préciser la destination avec -u"; exit $UNKNOWN; }
export PASSPHRASE FTP_PASSWORD
executer brut env LC_ALL=C duplicity collection-status "$cible"
grep -q '^Collection Status' <<< "$brut" || { echo "UNKNOWN - ${prefixe} : réponse inattendue"; exit $UNKNOWN; }
# Après une interruption, la chaîne peut n'être plus que « secondaire » : la dernière affichée est la plus récente
principale=$(awk '/^Chain start time:/ { t = "" ; p = 1 } p { t = t $0 "\n" } END { printf "%s", t }' <<< "$brut")
[[ -n "$principale" ]] || { signaler $CRITICAL "aucune sauvegarde à cette adresse"; conclure ""; }
fin=$(sed -nE 's/^Chain end time: //p' <<< "$principale" | head -n 1); debut=$(sed -nE 's/^Chain start time: //p' <<< "$principale" | head -n 1); nombre=$(sed -nE 's/^Number of contained backup sets: //p' <<< "$principale" | head -n 1)
[[ -n "$fin" && -n "$debut" ]] || { echo "UNKNOWN - ${prefixe} : dates de la chaîne illisibles"; exit $UNKNOWN; }
age_h=$(( ($(date +%s) - $(LC_ALL=C date -d "$fin" +%s)) / 3600 )); age_c=$(( ($(date +%s) - $(LC_ALL=C date -d "$debut" +%s)) / 86400 ))
comparer "$age_h" "$seuil_warning" "$seuil_critical" "dernière sauvegarde il y a $(duree $((age_h * 3600)))"
comparer "$age_c" "$complete" "" "dernière complète il y a ${age_c} j"
comparer "$nombre" "$longueur" "" "chaîne de ${nombre} sauvegardes"
restes=$(grep -E 'orphaned|incomplete' <<< "$brut" | grep -vE '^No orphaned|^Warning' | sed 's/^and //' | head -n 1)
[[ -n "$restes" ]] && signaler $WARNING "restes d'une sauvegarde interrompue (duplicity cleanup) : ${restes:0:100}"
mesure age_derniere "$age_h" "h" "$seuil_warning" "$seuil_critical"
mesure age_complete "$age_c" "j" "$complete"
mesure longueur_chaine "$nombre" "" "$longueur"
conclure "dernière sauvegarde il y a ${age_h} h, complète d'il y a ${age_c} j, chaîne de ${nombre}"
