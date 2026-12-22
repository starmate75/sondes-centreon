#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_logrotate.sh
# Description : Vérifie que logrotate passe, sans erreur de configuration, et
#               qu'aucun journal n'a échappé à la rotation
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_logrotate.sh [-H <n>] [-g <n>] [-d <valeur>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une accolade oubliée dans un fichier de /etc/logrotate.d, et la rotation
# s'arrête pour ce service ou pour tous ceux qui suivent. Rien ne casse avant
# que /var/log ne soit plein.
#
# Droits : root, donc sudo dans la commande NRPE ; les fichiers d'état et une
# partie des journaux lui sont réservés
#
# Contrôles :
#   - fichier d'état plus vieux que -H heures (défaut 48) → CRITICAL :
#     logrotate ne passe plus
#   - erreur relevée dans un passage à blanc → CRITICAL, avec le fichier en
#     cause
#   - journal actif de plus de -g Go (défaut 1) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur aux journaux volumineux :
#   ./check_logrotate.sh -g 10 -E '/journal/|/audit/'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_logrotate]=/usr/bin/sudo /usr/lib/nagios/plugins/check_logrotate.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

age=48
taille=1
dossier="/var/log"
exclusion="/journal/"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -H  Âge maximum du dernier passage, en heures (défaut 48)
  -g  Taille d'un journal avant WARNING, en Go (défaut 1)
  -d  Répertoire des journaux (défaut /var/log)
  -E  Expression régulière des chemins à ignorer (défaut /journal/)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "H:g:d:E:t:h" opt; do
    case $opt in
        H) age="$OPTARG" ;;
        g) taille="$OPTARG" ;;
        d) dossier="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age taille delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in logrotate timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Logrotate"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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
statut=""
for candidat in /var/lib/logrotate/status /var/lib/logrotate/logrotate.status /var/lib/logrotate.status; do [[ -f "$candidat" ]] && statut=$candidat; done
if [[ -z "$statut" ]]; then signaler $CRITICAL "logrotate n'est jamais passé (aucun fichier d'état)"; age_h=0
else
    age_h=$(( ($(date +%s) - $(stat -c %Y "$statut")) / 3600 ))
    comparer "$age_h" "" "$age" "dernier passage il y a ${age_h} h"
fi
# Passage à blanc : ne modifie rien, mais lit toute la configuration
essai=$(timeout "$delai" logrotate -d /etc/logrotate.conf 2>&1 </dev/null); code_retour=$?
(( code_retour == 124 )) && signaler $UNKNOWN "passage à blanc inachevé en ${delai} s"
erreurs=$(grep -E '^error:' <<< "$essai" | sed 's/^error: *//')
nombre=$(grep -c . <<< "$erreurs")
(( nombre > 0 )) && signaler $CRITICAL "${nombre} erreur(s) de configuration : $(head -1 <<< "$erreurs" | cut -c1-160)"
gros=0
while IFS=$'\t' read -r octets_f chemin; do
    [[ -z "$chemin" ]] && continue
    [[ -n "$exclusion" && "$chemin" =~ $exclusion ]] && continue
    gros=$((gros + 1)); signaler $WARNING "${chemin} : $(octets "$octets_f")"
done < <(find "$dossier" -xdev -type f ! -name '*.gz' ! -name '*.xz' ! -name '*.zst' ! -name '*.bz2' -size +"$(LC_ALL=C awk -v g="$taille" 'BEGIN { printf "%d", g * 1048576 }')"k -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -20)
suivis=$(grep -c '^"' "${statut:-/dev/null}" 2>/dev/null)
mesure age_dernier_passage "$age_h" "h" "" "$age"
mesure erreurs "$nombre" "" "" 1
mesure journaux_volumineux "$gros" "" 1
mesure journaux_suivis "${suivis:-0}"
conclure "dernier passage il y a ${age_h} h, ${suivis} journal(aux) suivi(s), configuration sans erreur"
