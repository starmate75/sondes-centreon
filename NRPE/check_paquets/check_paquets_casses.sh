#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_paquets_casses.sh
# Description : Détecte une base de paquets abîmée (installation interrompue,
#               dépendance manquante, paquet à moitié configuré) sur Debian,
#               Ubuntu, RHEL et dérivés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_paquets_casses.sh [-B] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une mise à jour coupée par un redémarrage laisse des paquets « à moitié
# configurés ». Tout fonctionne, mais plus aucune mise à jour de sécurité ne
# passe : apt s'arrête à la première erreur, chaque nuit, en silence.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - paquet à moitié installé, non configuré ou à réinstaller → CRITICAL
#   - dépendance manquante → CRITICAL ; double version d'un même paquet (RHEL)
#     → WARNING
#   - paquet figé, donc jamais mis à jour → WARNING, sauf avec -B
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Noyau figé volontairement :
#   ./check_paquets_casses.sh -B
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_paquets_casses]=/usr/bin/sudo /usr/lib/nagios/plugins/check_paquets_casses.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

bloques_ok=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -B  Ne pas signaler les paquets figés (apt-mark hold, versionlock)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "Bt:h" opt; do
    case $opt in
        B) bloques_ok=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v timeout >/dev/null 2>&1 || { echo "UNKNOWN - timeout introuvable"; exit $UNKNOWN; }

prefixe="État des paquets"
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
casses=0; manquants=0; figes=0; total=0
if command -v dpkg-query >/dev/null 2>&1; then
    executer liste dpkg-query -W -f '${db:Status-Abbrev}|${Package}\n'
    total=$(grep -c '^ii\|^hi' <<< "$liste")
    # Troisième lettre R : à réinstaller ; deuxième : U, F, H, W, t = état intermédiaire
    abimes=$(grep -E '^(.[UFHWt]|..R)' <<< "$liste" | cut -d'|' -f2)
    casses=$(grep -c . <<< "$abimes")
    (( casses > 0 )) && signaler $CRITICAL "${casses} paquet(s) à moitié installé(s) : $(head -5 <<< "$abimes" | paste -sd, | sed 's/,/, /g') (dpkg --configure -a)"
    codes_admis="0|100"
    executer controle apt-get check -qq
    if (( code_retour != 0 )); then
        manquants=$(grep -cE '(Depends|Dépend)' <<< "$(cat "$journal_erreurs")${controle}")
        if grep -qE 'lock|verrou' "$journal_erreurs"; then signaler $UNKNOWN "une autre installation est en cours, dépendances non vérifiées"
        else signaler $CRITICAL "dépendances non satisfaites : $(grep -E 'Depends|Dépend|^E:' "$journal_erreurs" | head -1 | sed 's/^ *//;s/^E: *//' | cut -c1-140) (apt --fix-broken install)"; fi
    fi
    figes_noms=$(grep '^h' <<< "$liste" | cut -d'|' -f2)
elif command -v rpm >/dev/null 2>&1; then
    total=$(rpm -qa 2>/dev/null | wc -l)
    codes_admis="0|1"
    LC_ALL=C executer controle dnf -q -C check --dependencies
    manquants=$(grep -cE 'has missing requires|is obsoleted by|has installed conflict' <<< "$controle")
    (( manquants > 0 )) && signaler $CRITICAL "${manquants} dépendance(s) manquante(s) : $(grep -E 'has missing|conflict|obsoleted' <<< "$controle" | head -1 | cut -c1-140)"
    doubles=$(rpm -qa --qf '%{NAME}.%{ARCH}\n' 2>/dev/null | grep -vE '^(kernel|gpg-pubkey|kmod-)' | sort | uniq -d)
    casses=$(grep -c . <<< "$doubles")
    (( casses > 0 )) && signaler $WARNING "${casses} paquet(s) présents en double version : $(head -5 <<< "$doubles" | paste -sd, | sed 's/,/, /g') (dnf remove --duplicates)"
    figes_noms=$(grep -hvE '^ *(#|$)' /etc/dnf/plugins/versionlock.list 2>/dev/null)
else
    echo "UNKNOWN - ${prefixe} : ni dpkg ni rpm sur cette machine"; exit $UNKNOWN
fi
(( total > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun paquet lu"; exit $UNKNOWN; }
figes=$(grep -c . <<< "$figes_noms")
(( figes > 0 && bloques_ok == 0 )) && signaler $WARNING "${figes} paquet(s) figé(s), jamais mis à jour : $(head -5 <<< "$figes_noms" | paste -sd, | cut -c1-140)"
mesure paquets "$total"
mesure paquets_casses "$casses" "" "" 1
mesure dependances_manquantes "$manquants" "" "" 1
mesure paquets_figes "$figes"
conclure "${total} paquets installés, base saine, ${figes} figé(s)"
