#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_luks.sh
# Description : Vérifie les volumes chiffrés LUKS : ouverts comme prévu, format
#               et dérivation de clé à jour, clés de secours et sauvegarde de
#               l'en-tête
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_luks.sh [-x <valeur>] [-m <n>] [-B <valeur>] [-j <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# L'en-tête LUKS tient sur 16 Mo ; abîmé, tout le disque est perdu, mot de
# passe compris. Une seule clé enrôlée dans le TPM, et un changement de carte
# mère a le même effet.
#
# Le format LUKS1 et la dérivation PBKDF2 se cassent bien plus vite que LUKS2
# avec Argon2.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - volume attendu non ouvert → CRITICAL, sauf noauto dans crypttab
#   - moins de -m clés (défaut 1) → WARNING ; format LUKS1 → WARNING
#   - avec -B, en-tête sans sauvegarde (fichier contenant l'UUID ou le nom du
#     volume) ou plus vieille que -j jours → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Clé de secours et sauvegarde d'en-tête exigées :
#   ./check_luks.sh -m 2 -B /srv/sauvegardes/luks
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_luks]=/usr/bin/sudo /usr/lib/nagios/plugins/check_luks.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

exiges=""
cles_minimum=1
sauvegardes=""
jours=365
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -x  Volumes qui doivent être ouverts, séparés par des virgules (défaut : ceux
      de /etc/crypttab)
  -m  Clés exigées par volume (défaut 1 ; 2 pour imposer une clé de secours)
  -B  Répertoire des sauvegardes d'en-tête (facultatif)
  -j  Âge maximum de ces sauvegardes, en jours (défaut 365)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "x:m:B:j:t:h" opt; do
    case $opt in
        x) exiges="$OPTARG" ;;
        m) cles_minimum="$OPTARG" ;;
        B) sauvegardes="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in cles_minimum jours delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in cryptsetup timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="LUKS"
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
mapfile -t disques < <(blkid -t TYPE=crypto_LUKS -o device 2>/dev/null | sort -u)
if [[ -n "$exiges" ]]; then attendus=$(tr ',' '\n' <<< "$exiges")
else attendus=$(awk '!/^ *(#|$)/ && $4 !~ /noauto/ && $4 !~ /(^|,)(swap|plain|tmp)/ { print $1 }' /etc/crypttab 2>/dev/null); fi
(( ${#disques[@]} > 0 )) || [[ -n "$attendus" ]] || { echo "UNKNOWN - ${prefixe} : aucun volume LUKS sur cette machine"; exit $UNKNOWN; }
ouverts=0
while read -r nom; do
    [[ -z "$nom" ]] && continue
    if [[ -e "/dev/mapper/${nom}" ]]; then ouverts=$((ouverts + 1)); else signaler $CRITICAL "volume ${nom} fermé"; fi
done <<< "$attendus"
for d in "${disques[@]}"; do
    executer entete cryptsetup luksDump "$d"
    version=$(awk '/^Version:/ { print $2 }' <<< "$entete"); uuid=$(awk '/^UUID:/ { print $2 }' <<< "$entete")
    if [[ "$version" == "1" ]]; then
        cles=$(grep -cE '^Key Slot [0-9]+: ENABLED' <<< "$entete"); signaler $WARNING "${d} : ancien format LUKS1 (cryptsetup convert --type luks2)"
    else
        cles=$(awk '/^Keyslots:/ { k = 1; next } /^[A-Z]/ { k = 0 } k && /^ +[0-9]+: luks2/ { n++ } END { print n + 0 }' <<< "$entete")
        grep -q 'PBKDF: *argon2' <<< "$entete" || grep -qE '^ +[0-9]+: systemd-' <<< "$entete" || signaler $WARNING "${d} : aucune clé protégée par Argon2 (cryptsetup luksConvertKey)"
    fi
    LC_ALL=C awk -v c="$cles" -v m="$cles_minimum" 'BEGIN { exit !(c < m) }' && signaler $WARNING "${d} : ${cles} clé(s) pour ${cles_minimum} exigée(s)"
    [[ -z "$sauvegardes" ]] && continue
    [[ -d "$sauvegardes" ]] || { echo "UNKNOWN - ${prefixe} : ${sauvegardes} absent"; exit $UNKNOWN; }
    copie=$(find "$sauvegardes" -type f \( -name "*${uuid}*" -o -name "*$(basename "$d")*" \) -size +1000k -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1)
    if [[ -z "$copie" ]]; then signaler $WARNING "${d} : en-tête jamais sauvegardé (cryptsetup luksHeaderBackup)"
    else age=$(( ($(date +%s) - ${copie%%.*}) / 86400 )); comparer "$age" "$jours" "" "${d} : en-tête sauvegardé il y a ${age} j"; fi
done
mesure volumes "${#disques[@]}"
mesure volumes_ouverts "$ouverts"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${#disques[@]} volume(s) chiffré(s), ${ouverts} ouvert(s) comme prévu"
