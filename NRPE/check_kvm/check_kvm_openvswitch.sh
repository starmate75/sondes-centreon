#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_kvm_openvswitch.sh
# Description : Contrôle Open vSwitch sur un hyperviseur : démons, ponts, ports
#               en erreur, contrôleurs OpenFlow déconnectés et table des flux
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_kvm_openvswitch.sh [-b <valeur>] [-w <n>] [-E <valeur>]
#               [-P <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Quand une machine virtuelle disparaît sans nettoyage, son port reste dans la
# base avec la mention « could not open network device ». Ils s'accumulent, et
# le vrai port en panne se perd au milieu. Un contrôleur OpenFlow injoignable,
# lui, laisse les flux tels quels, jusqu'au redémarrage.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - ovsdb-server ou ovs-vswitchd muet → CRITICAL
#   - pont exigé par -b absent → CRITICAL
#   - port en erreur → WARNING, avec le message
#   - contrôleur OpenFlow déconnecté → CRITICAL
#   - paquets perdus entre le noyau et vswitchd (lost) ≥ -P pour 100 000
#     recherches → WARNING ; flux ≥ -w % de la limite → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Pont des machines et pont de stockage :
#   ./check_kvm_openvswitch.sh -b br-int,br-san
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_kvm_openvswitch]=/usr/bin/sudo /usr/lib/nagios/plugins/check_kvm_openvswitch.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

ponts=""
seuil_warning=80
exclusion=""
sans_perte=1000
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -b  Ponts exigés, séparés par des virgules
  -w  Flux du chemin rapide avant WARNING, en % de la limite (défaut 80)
  -E  Expression régulière des ports à ignorer
  -P  Paquets perdus depuis le démarrage pour 100 000 recherches avant WARNING
      (défaut 1000)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "b:w:E:P:t:h" opt; do
    case $opt in
        b) ponts="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        P) sans_perte="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning sans_perte delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v ovs-vsctl >/dev/null 2>&1 || { echo "UNKNOWN - ovs-vsctl introuvable"; exit $UNKNOWN; }

prefixe="Open vSwitch"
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
codes_admis="0|1"
executer base ovs-vsctl --timeout=8 list-br
(( code_retour == 0 )) || { echo "CRITICAL - ${prefixe} : ovsdb-server ne répond pas ($(tail -n 1 "$journal_erreurs" | tr '|' '/' | cut -c1-120))"; exit $CRITICAL; }
codes_admis="[0-9]+"
executer version ovs-appctl --timeout=8 version
(( code_retour == 0 )) || version=""
if [[ -z "$version" ]]; then signaler $CRITICAL "ovs-vswitchd ne répond pas : les nouveaux flux ne sont plus traités"; fi
nb_ponts=$(grep -c . <<< "$base")
for p in ${ponts//,/ }; do grep -qxF "$p" <<< "$base" || signaler $CRITICAL "pont ${p} absent"; done
codes_admis=0
executer interfaces ovs-vsctl --timeout=8 --format=csv --data=bare --no-headings --columns=name,error,link_state list Interface
ports=0; en_erreur=0
while IFS=, read -r nom erreur _; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    ports=$((ports + 1)); erreur=${erreur//\"/}
    [[ -n "$erreur" ]] && { en_erreur=$((en_erreur + 1)); signaler $WARNING "port ${nom} : ${erreur:0:100}"; }
done <<< "$interfaces"
executer controleurs ovs-vsctl --timeout=8 --format=csv --data=bare --no-headings --columns=target,is_connected list Controller
nb_controleurs=0
while IFS=, read -r cible lie; do
    [[ -z "$cible" ]] && continue
    nb_controleurs=$((nb_controleurs + 1)); [[ "$lie" == "true" ]] || signaler $CRITICAL "contrôleur ${cible} déconnecté"
done <<< "$controleurs"
flux=0
if [[ -n "$version" ]]; then
    codes_admis="0|1|2"; executer chemin ovs-appctl --timeout=8 dpctl/show -s
    read -r trouves rates perdus flux < <(awk '/lookups:/ { for (i = 1; i <= NF; i++) { split($i, c, ":"); if (c[1] == "hit") h += c[2]; if (c[1] == "missed") m += c[2]; if (c[1] == "lost") l += c[2] } } $1 == "flows:" { f += $2 } END { printf "%.0f %.0f %.0f %d\n", h, m, l, f }' <<< "$chemin")
    recherches=$((trouves + rates))
    if (( recherches > 10000 )); then part=$((perdus * 100000 / recherches)); comparer "$part" "$sans_perte" "" "${perdus} paquets perdus faute de traitement (${part} pour 100 000)"; fi
    executer montees ovs-appctl --timeout=8 upcall/show
    limite=$(grep -oE 'limit [0-9]+' <<< "$montees" | awk '{ if ($2 > m) m = $2 } END { print m + 0 }')
    (( limite > 0 )) && comparer "$((flux * 100 / limite))" "$seuil_warning" "" "${flux} flux pour une limite de ${limite}"
    mesure paquets_perdus "$perdus" "c"
fi
mesure ports "$ports"
mesure ports_en_erreur "$en_erreur" "" 1
mesure flux "$flux"
conclure "${nb_ponts} pont(s), ${ports} port(s) sans erreur, ${flux} flux$( (( nb_controleurs > 0 )) && echo ", ${nb_controleurs} contrôleur(s) reliés")"
