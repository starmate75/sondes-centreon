#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_durcissement_services.sh
# Description : Donne l'exposition des services systemd selon systemd-analyze
#               security, et signale ceux qui dépassent une note
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_durcissement_services.sh [-u <valeur>] [-w <n>]
#               [-c <n>] [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# 10 veut dire qu'un service compromis peut tout faire sur la machine. Beaucoup
# de démons livrés tels quels sont à 9,6 ; la note sert surtout aux services
# écrits sur place, qu'on durcit en quelques lignes (NoNewPrivileges,
# ProtectSystem, PrivateTmp) et dont on ne veut pas voir le réglage
# disparaître.
#
# Contrôles :
#   - exposition ≥ -w / -c (défaut 9,8 / aucun)
#   - service demandé par -u introuvable → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Application maison, durcie à 4 :
#   ./check_durcissement_services.sh -u application.service -w 4.5 -c 6
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_durcissement_services]=/usr/lib/nagios/plugins/check_durcissement_services.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

unites=""
seuil_warning=9.8
seuil_critical=""
exclusion="^(getty|serial-getty|user|systemd-|emergency|rescue|autovt)"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Services à juger, séparés par des virgules (défaut : tous ceux qui
      tournent)
  -w  Exposition avant WARNING, de 0 à 10 (défaut 9.8)
  -c  Exposition avant CRITICAL, de 0 à 10 (facultatif)
  -E  Expression régulière des services à ignorer (défaut : getty, sessions et
      services de systemd)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "u:w:c:E:t:h" opt; do
    case $opt in
        u) unites="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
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
for outil in systemd-analyze jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Durcissement des services"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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

if [[ -n "$unites" ]]; then mapfile -t liste < <(tr ',' '\n' <<< "$unites" | sed '/\./!s/$/.service/'); exclusion=""
else mapfile -t liste < <(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{ print $1 }'); fi
(( ${#liste[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun service lu"; exit $UNKNOWN; }
total=0; exposes=0; pire=0; pire_nom=""; examinables=()
for u in "${liste[@]}"; do
    [[ -n "$exclusion" && "$u" =~ $exclusion ]] && continue
    [[ -n "$unites" && "$(systemctl show "$u" -p LoadState --value 2>/dev/null)" != "loaded" ]] && { signaler $CRITICAL "service ${u} introuvable"; continue; }
    examinables+=("$u")
done
# Le tableau général couvre les services en route ; un service demandé mais arrêté s'interroge seul
codes_admis="0|1"; LC_ALL=C executer tableau systemd-analyze security --no-pager --json=short
notes=$(for u in "${examinables[@]}"; do
    n=$(jq -r --arg u "$u" 'first(.[] | select(.unit == $u) | .exposure) // empty' <<< "$tableau")
    [[ -z "$n" && -n "$unites" ]] && n=$(LC_ALL=C timeout "$delai" systemd-analyze security --no-pager "$u" 2>/dev/null | sed -nE 's/.*Overall exposure level for [^:]*: ([0-9.]+).*/\1/p')
    [[ -n "$n" || -n "$unites" ]] && echo "$u ${n:-illisible}"
done)
while read -r nom note; do
    [[ -z "$nom" ]] && continue
    [[ "$note" =~ ^[0-9.]+$ ]] || { signaler $UNKNOWN "${nom} : note illisible"; continue; }
    total=$((total + 1))
    LC_ALL=C awk -v a="$note" -v b="$pire" 'BEGIN { exit !(a > b) }' && { pire=$note; pire_nom=$nom; }
    LC_ALL=C awk -v a="$note" -v b="$seuil_warning" 'BEGIN { exit !(a >= b) }' && exposes=$((exposes + 1))
    comparer "$note" "$seuil_warning" "$seuil_critical" "${nom} exposé à ${note} sur 10"
done <<< "$notes"
if (( total == 0 )); then [[ ${#problemes[@]} -gt 0 ]] && conclure ""; echo "UNKNOWN - ${prefixe} : aucune note obtenue de systemd-analyze"; exit $UNKNOWN; fi
mesure services "$total"
mesure services_exposes "$exposes"
mesure exposition_maximale "$pire" "" "$seuil_warning" "$seuil_critical"
conclure "${total} service(s) jugé(s), le plus exposé : ${pire_nom} (${pire} sur 10)"
