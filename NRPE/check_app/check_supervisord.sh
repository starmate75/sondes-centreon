#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_supervisord.sh
# Description : Contrôle les programmes gérés par Supervisor : programme en
#               échec, en boucle de relance ou arrêté
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_supervisord.sh [-F <valeur>] [-S] [-e <valeur>]
#               [-x <valeur>] [-n <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Supervisor abandonne un programme après quelques relances ratées (état FATAL)
# et n'y revient plus. Le service supervisord, lui, reste actif pour systemd.
#
# Avec -S, autoriser la commande : centreon-engine ALL=(root) NOPASSWD:
# /usr/bin/supervisorctl status
#
# Contrôles :
#   - programme FATAL, ou EXITED avec une erreur → CRITICAL ; en relance
#     (BACKOFF) → CRITICAL
#   - programme arrêté (STOPPED) ou terminé normalement → WARNING s'il est
#     exigé (-e), ignoré sinon
#   - programme démarré depuis moins de -n secondes (défaut 60) → WARNING
#   - programme exigé (-e) absent → CRITICAL
#   - supervisord injoignable → CRITICAL ; socket interdite → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_supervisord]=/usr/lib/nagios/plugins/check_supervisord.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

configuration=""
sudo=0
exiges=""
exclusion=""
stabilite=60
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -F  Fichier de configuration de Supervisor (celui par défaut de supervisorctl
      sinon)
  -S  Lancer supervisorctl par sudo
  -e  Programmes qui doivent tourner, séparés par des virgules
      (groupe:programme si besoin)
  -x  Expression régulière des programmes à ignorer
  -n  Durée de marche sous laquelle un programme est signalé, en secondes
      (défaut 60 ; 0 : jamais)
  -t  Délai maximum en secondes (défaut 20)
AIDE
}

while getopts "F:Se:x:n:t:h" opt; do
    case $opt in
        F) configuration="$OPTARG" ;;
        S) sudo=1 ;;
        e) exiges="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        n) stabilite="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in stabilite delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in supervisorctl timeout awk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Supervisor"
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

commande=(timeout "$delai")
(( sudo == 1 )) && commande+=(sudo -n)
commande+=(supervisorctl)
[[ -n "$configuration" ]] && commande+=(-c "$configuration")
sortie=$("${commande[@]}" status 2>&1)
case $sortie in
    *"Permission denied"*|*"ermission non accord"*|*"assword is required"*|*"requires authentication"*) echo "UNKNOWN - ${prefixe} : accès refusé, essayer l'option -S"; exit $UNKNOWN ;;
    *"no such file"*|*"refused"*|*"SHUTDOWN_STATE"*) echo "CRITICAL - ${prefixe} : supervisord injoignable ($(head -1 <<< "$sortie" | cut -c1-120))"; exit $CRITICAL ;;
esac
total=0; en_marche=0; connus=" "
exiges_entoures=",${exiges},"
while read -r nom statut reste; do
    [[ "$statut" =~ ^(RUNNING|STARTING|STOPPED|STOPPING|BACKOFF|EXITED|FATAL|UNKNOWN)$ ]] || continue
    connus+="${nom} "
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    total=$((total + 1))
    case $statut in
        RUNNING)
            en_marche=$((en_marche + 1))
            # « pid 12, uptime 1 day, 0:01:05 »
            marche=$(awk '{ j = 0; for (i = 1; i <= NF; i++) if ($i ~ /^day/) j = $(i - 1); n = split($NF, h, ":"); print j * 86400 + h[1] * 3600 + h[2] * 60 + h[3] }' <<< "$reste")
            (( marche < ${stabilite%.*} )) && signaler $WARNING "${nom} relancé il y a ${marche} s" ;;
        STARTING) signaler $WARNING "${nom} en cours de démarrage" ;;
        FATAL) signaler $CRITICAL "${nom} abandonné (${reste:0:100})" ;;
        BACKOFF) signaler $CRITICAL "${nom} en relance (${reste:0:100})" ;;
        *) [[ "$exiges_entoures" == *",${nom},"* ]] && signaler $WARNING "${nom} ${statut} (${reste:0:80})" ;;
    esac
done <<< "$sortie"
IFS=',' read -r -a liste <<< "$exiges"
for nom in "${liste[@]}"; do
    [[ "$connus" == *" ${nom} "* ]] || signaler $CRITICAL "programme ${nom} absent"
done
(( total == 0 && etat == OK )) && { echo "UNKNOWN - ${prefixe} : aucun programme listé ($(head -1 <<< "$sortie" | tr '|' '/' | cut -c1-120))"; exit $UNKNOWN; }
mesure programmes "$total"
mesure programmes_en_marche "$en_marche"
conclure "${en_marche} programme(s) en marche sur ${total}"
