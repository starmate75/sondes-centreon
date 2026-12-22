#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_clamav.sh
# Description : Supervise le démon antivirus ClamAV : détection prouvée sur le
#               fichier de test EICAR, âge des signatures et file d'analyse
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_clamav.sh <ip> [-p <n>] [-s <valeur>] [-w <n>] [-c <n>]
#               [-q <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# clamd répond PONG même avec des signatures d'il y a six mois. La sonde lui
# donne à analyser le fichier de test EICAR, inoffensif et reconnu par tous les
# antivirus : s'il ne le voit pas, il ne verra rien d'autre. Le fichier est
# reconstitué en mémoire, jamais écrit.
#
# Contrôles :
#   - injoignable, ou EICAR non détecté → CRITICAL
#   - signatures plus vieilles que -w / -c jours (défaut 3 / 7)
#   - fichiers en attente ≥ -q (défaut 10) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_clamav.sh 192.0.2.10
#
#   Démon local, par sa socket :
#   ./check_clamav.sh 127.0.0.1 -s /run/clamav/clamd.ctl
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_clamav.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
port=3310
prise=""
age_warning=3
age_critical=7
file_warning=10
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur ClamAV (premier argument)
  -p  Port (défaut 3310)
  -s  Socket locale de clamd, à la place du port (exemple :
      /run/clamav/clamd.ctl ; demande nc)
  -w  Âge des signatures avant WARNING, en jours (défaut 3)
  -c  Âge des signatures avant CRITICAL, en jours (défaut 7)
  -q  Fichiers en attente d'analyse avant WARNING (défaut 10)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:s:w:c:q:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        s) prise="$OPTARG" ;;
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
        q) file_warning="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port age_warning age_critical file_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in timeout od; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="ClamAV ${hote}"
etat=$OK
problemes=()
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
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

[[ -n "$prise" ]] && prefixe="ClamAV ${prise}"
if [[ -n "$prise" ]]; then
    [[ -S "$prise" ]] || { echo "CRITICAL - ${prefixe} : socket absente, démon arrêté"; exit $CRITICAL; }
    [[ -w "$prise" ]] || { echo "UNKNOWN - ${prefixe} : socket interdite à ce compte"; exit $UNKNOWN; }
    command -v nc >/dev/null 2>&1 || { echo "UNKNOWN - nc introuvable, nécessaire avec -s"; exit $UNKNOWN; }
fi
# Envoie l'entrée standard à clamd et écrit sa réponse
interroger() {
    if [[ -n "$prise" ]]; then timeout "$delai" nc -U "$prise" 2>/dev/null | tr -d '\0'
    else timeout "$delai" bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 9; cat >&3; cat <&3' "$hote" "$port" 2>/dev/null | tr -d '\0'; fi
}
version=$(printf 'zVERSION\0' | interroger)
[[ "$version" == ClamAV* ]] || { echo "CRITICAL - ${prefixe} : aucune réponse de clamd"; exit $CRITICAL; }
IFS=/ read -r moteur base date_base <<< "$version"
# Écrit en deux morceaux pour que la sonde elle-même ne soit pas prise pour un virus
morceau_1='X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR'
morceau_2='-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
verdict=$( { printf 'zINSTREAM\0\x00\x00\x00\x44%s%s\x00\x00\x00\x00' "$morceau_1" "$morceau_2"; } | interroger)
[[ "$verdict" == *FOUND* ]] || signaler $CRITICAL "fichier de test EICAR non détecté (${verdict:-aucune réponse})"
texte="signatures absentes"
if [[ -n "$date_base" ]] && date_unix=$(LC_ALL=C date -d "$date_base" +%s 2>/dev/null); then
    age=$(( ($(date +%s) - date_unix) / 86400 ))
    (( age < 0 )) && age=0
    comparer "$age" "$age_warning" "$age_critical" "signatures vieilles de ${age} jours"
    mesure age_signatures "$age" j "$age_warning" "$age_critical"
    texte="signatures ${base} vieilles de ${age} j"
else
    signaler $CRITICAL "aucune base de signatures chargée"
fi
statistiques=$(printf 'zSTATS\0' | interroger)
file=$(awk '/^QUEUE:/ { s += $2 } END { print s + 0 }' <<< "$statistiques")
comparer "$file" "$file_warning" "" "${file} fichiers en attente d'analyse"
mesure file "$file" "" "$file_warning"
conclure "${moteur}, EICAR détecté, ${texte}"
