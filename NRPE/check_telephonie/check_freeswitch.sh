#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_freeswitch.sh
# Description : Surveille un serveur FreeSWITCH : profils SIP, passerelles
#               opérateur, appels en cours et réserve du processeur
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_freeswitch.sh [-p <valeur>] [-w <n>] [-c <n>] [-l <n>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un profil qui ne trouve pas son adresse au démarrage reste absent sans
# arrêter FreeSWITCH : le service tourne et plus personne n'appelle.
#
# Le mot de passe de la console se lit dans /etc/fs_cli.conf ou ~/.fs_cli_conf.
#
# Contrôles :
#   - Console injoignable → CRITICAL
#   - Profil SIP arrêté, ou attendu et absent → CRITICAL
#   - Passerelle qui ne répond plus ou refuse l'enregistrement → CRITICAL ; en
#     cours d'enregistrement → WARNING
#   - Sessions en cours, en part du maximum réglé
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Les deux profils livrés d'origine doivent tourner :
#   ./check_freeswitch.sh -p internal,external
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_freeswitch]=/usr/lib/nagios/plugins/check_freeswitch.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

profils=""
part_warn=70
part_crit=90
latence=300
exclusion="^example\.com$"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Profils SIP attendus, séparés par des virgules (défaut : aucun nommé)
  -w  Sessions en % du maximum, WARNING (défaut 70)
  -c  Sessions en % du maximum, CRITICAL (défaut 90)
  -l  Temps de réponse d'une passerelle en ms, WARNING (défaut 300)
  -E  Expression régulière des passerelles à ignorer (défaut : celle d'exemple)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:w:c:l:E:t:h" opt; do
    case $opt in
        p) profils="$OPTARG" ;;
        w) part_warn="$OPTARG" ;;
        c) part_crit="$OPTARG" ;;
        l) latence="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in part_warn part_crit latence delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v fs_cli >/dev/null 2>&1 || { echo "UNKNOWN - fs_cli introuvable"; exit $UNKNOWN; }

prefixe="FreeSWITCH"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
}

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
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

codes_admis='[0-9]+'
executer statut fs_cli -x status
if [[ ! "$statut" =~ ([0-9]+)\ session\(s\)\ -\ peak ]]; then
    signaler $CRITICAL "console injoignable : service arrêté, ou mot de passe de fs_cli différent"
    conclure ""
fi
sessions=${BASH_REMATCH[1]}
[[ "$statut" =~ ([0-9]+)\ session\(s\)\ max ]] && maximum=${BASH_REMATCH[1]}
[[ "$statut" =~ min\ idle\ cpu\ [0-9.]+/([0-9.]+) ]] && repos=${BASH_REMATCH[1]}
executer listing fs_cli -x "sofia status"
executer portes fs_cli -x "sofia xmlstatus gateway"
[[ "$portes" == *"<gateways>"* ]] || lecture_ratee

vus=","; marche=0
while IFS="$SEP" read -r nom etat_profil; do
    [[ -z "$nom" ]] && continue
    if [[ "$etat_profil" == RUNNING* ]]; then
        # Un profil tient une ligne par transport : UDP, WS, WSS
        [[ "$vus" != *",${nom},"* ]] && { marche=$((marche + 1)); vus+="${nom},"; }
    else signaler $CRITICAL "profil ${nom} : ${etat_profil}"; fi
done < <(awk -F'\t' -v s="$SEP" '$2 ~ /^ *profile *$/ { gsub(/ /, "", $1); sub(/^ */, "", $4); sub(/ *$/, "", $4); print $1 s $4 }' <<< "$listing")
(( marche == 0 )) && signaler $CRITICAL "aucun profil SIP en marche"
for nom in ${profils//,/ }; do
    [[ "$vus" == *",${nom},"* ]] || signaler $CRITICAL "profil ${nom} absent"
done

suivies=0
while IFS="$SEP" read -r nom etat_porte sante ping suivi; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivies=$((suivies + 1))
    case $etat_porte in
        REGED|NOREG)
            if [[ "$sante" != "UP" ]]; then signaler $CRITICAL "passerelle ${nom} ne répond plus"
            elif (( suivi > 0 )); then
                [[ "$etat_porte" == "NOREG" || "$ping" != "0.00" ]] && comparer "$ping" "$latence" "" "passerelle ${nom} : réponse en ${ping} ms"
                mesure "reponse_${nom}" "$ping" ms "$latence"
            fi ;;
        TRYING|REGISTER|EXPIRED|UNREGISTER)
            if [[ "$sante" == "UP" ]]; then signaler $WARNING "passerelle ${nom} : enregistrement en cours"
            else signaler $CRITICAL "passerelle ${nom} : enregistrement sans réponse"; fi ;;
        *) signaler $CRITICAL "passerelle ${nom} : enregistrement refusé ou sans réponse (${etat_porte})" ;;
    esac
done < <(awk -v s="$SEP" 'function v() { sub(/^[^>]*>/, ""); sub(/<.*/, ""); return $0 }
    /<name>/ { n = v() } /<state>/ { e = v() } /<status>/ { h = v() } /<pingtime>/ { p = v() } /<pingfreq>/ { f = v() }
    /<\/gateway>/ { print n s e s h s (p == "" ? 0 : p) s (f == "" ? 0 : f); n = e = h = p = f = "" }' <<< "$portes")

part=0
(( ${maximum:-0} > 0 )) && part=$(pourcent "$sessions" "$maximum")
comparer "$part" "$part_warn" "$part_crit" "${sessions} sessions sur ${maximum:-?} possibles"
mesure sessions "$sessions"
mesure sessions_part "$part" % "$part_warn" "$part_crit"
[[ -n "${repos:-}" ]] && mesure processeur_libre "$repos" %
mesure passerelles "$suivies"
conclure "${marche} profil(s) SIP, ${suivies} passerelle(s), ${sessions} session(s)"
