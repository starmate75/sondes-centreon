#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_onduleur_apc.sh
# Description : Surveille un onduleur APC par sa carte réseau en SNMP :
#               alimentation, batterie, autonomie, charge et température
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_onduleur_apc.sh <ip> [-p <n>] [-C <valeur>]
#               [-v <valeur>] [-F <valeur>] [-a <n>] [-A <n>] [-l <n>] [-L <n>]
#               [-b <n>] [-B <n>] [-T <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une batterie usée ne se voit pas tant que le courant est là : l'indicateur de
# remplacement et l'autonomie estimée sont les deux seuls signes avant la
# coupure.
#
# Contrôles :
#   - Sur batterie → WARNING, CRITICAL quand l'autonomie ou la charge passe
#     sous son seuil
#   - Contournement (bypass) ou mise en veille → WARNING ; sortie coupée →
#     CRITICAL
#   - Batterie faible, en défaut ou absente → CRITICAL ; à remplacer → WARNING
#   - Autotest échoué → WARNING
#   - Charge en sortie et température interne
#
# Fichier d'identifiants SNMP (-F), pour ne rien laisser dans la commande :
#   SNMP_COMMUNAUTE="..."
# ou, en SNMPv3 (-v 3) :
#   SNMP_UTILISATEUR="centreon"
#   SNMP_NIVEAU="authPriv"
#   SNMP_PROTO_AUTH="SHA"
#   SNMP_CLE_AUTH="..."
#   SNMP_PROTO_CHIFFREMENT="AES"
#   SNMP_CLE_CHIFFREMENT="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_onduleur_apc.sh 192.0.2.10
#
#   Autonomie exigée d'une demi-heure :
#   ./check_onduleur_apc.sh 192.0.2.10 -a 45 -A 30
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_onduleur_apc.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=161
communaute="public"
version="2c"
fichier_snmp=""
autonomie_warn=15
autonomie_crit=5
charge_warn=80
charge_crit=95
batterie_warn=80
batterie_crit=40
temperature_warn=40
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de l'équipement (premier argument)
  -p  Port (défaut 161)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c ou 3 (défaut 2c)
  -F  Fichier d'identifiants SNMP : communauté ou compte SNMPv3
  -a  Autonomie en minutes, WARNING (défaut 15)
  -A  Autonomie en minutes, CRITICAL (défaut 5)
  -l  Charge en sortie en %, WARNING (défaut 80)
  -L  Charge en sortie en %, CRITICAL (défaut 95)
  -b  Batterie en %, WARNING (défaut 80)
  -B  Batterie en %, CRITICAL (défaut 40)
  -T  Température interne en °C, WARNING (défaut 40)
  -t  Délai maximum par requête en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:v:F:a:A:l:L:b:B:T:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        F) fichier_snmp="$OPTARG" ;;
        a) autonomie_warn="$OPTARG" ;;
        A) autonomie_crit="$OPTARG" ;;
        l) charge_warn="$OPTARG" ;;
        L) charge_crit="$OPTARG" ;;
        b) batterie_warn="$OPTARG" ;;
        B) batterie_crit="$OPTARG" ;;
        T) temperature_warn="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port autonomie_warn autonomie_crit charge_warn charge_crit batterie_warn batterie_crit temperature_warn delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snmpget snmpbulkwalk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Onduleur APC ${hote}"
[[ "$version" =~ ^(1|2c|3)$ ]] || { echo "UNKNOWN - Version SNMP attendue : 1, 2c ou 3"; exit $UNKNOWN; }
if [[ -n "$fichier_snmp" ]]; then
    [[ -r "$fichier_snmp" ]] || { echo "UNKNOWN - ${fichier_snmp} introuvable ou illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_snmp"
    communaute=${SNMP_COMMUNAUTE:-$communaute}
fi
[[ "$version" == "3" && -z "${SNMP_UTILISATEUR:-}" ]] && { echo "UNKNOWN - SNMPv3 : SNMP_UTILISATEUR attendu dans le fichier donné par -F"; exit $UNKNOWN; }

# Communauté et clés passent par un snmp.conf privé : jamais dans la liste des
# processus. MIBS vide : aucune MIB à installer sur le poller
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$dossier"' EXIT
export SNMPCONFPATH="$dossier" SNMP_PERSISTENT_DIR="$dossier" MIBS=""
{
    printf 'defVersion %s
' "$version"
    if [[ "$version" == "3" ]]; then
        printf 'defSecurityName %s
defSecurityLevel %s
' "$SNMP_UTILISATEUR" "${SNMP_NIVEAU:-authPriv}"
        [[ -n "${SNMP_CLE_AUTH:-}" ]] && printf 'defAuthType %s
defAuthPassphrase "%s"
' "${SNMP_PROTO_AUTH:-SHA}" "$SNMP_CLE_AUTH"
        [[ -n "${SNMP_CLE_CHIFFREMENT:-}" ]] && printf 'defPrivType %s
defPrivPassphrase "%s"
' "${SNMP_PROTO_CHIFFREMENT:-AES}" "$SNMP_CLE_CHIFFREMENT"
    else
        printf 'defCommunity "%s"
' "$communaute"
    fi
} > "${dossier}/snmp.conf"
cible="udp:${hote}:${port}"
[[ "$hote" == *:* ]] && cible="udp6:[${hote}]:${port}"
options_snmp=(-Oqntx -t "$delai" -r 1)
parcours_snmp="snmpbulkwalk"
[[ "$version" == "1" ]] && parcours_snmp="snmpwalk"
snmp_joint=0
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Centreon tuerait la sonde sans un mot : mieux vaut conclure avant
verifier_budget() {
    (( SECONDS < BUDGET )) && return
    echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"
    exit $UNKNOWN
}

# Termine la sonde sur une lecture ratée : une table lue à moitié serait un faux OK
echec_snmp() {
    local motif_snmp
    motif_snmp=$(grep -v '^ *$' "${dossier}/erreurs" | tail -1 | tr '|' '/' | cut -c1-140)
    case $motif_snmp in
        *imeout*|*"No Response"*|"")
            if (( ${snmp_joint:-0} == 1 )); then echo "UNKNOWN - ${prefixe} : lecture interrompue, l'équipement a cessé de répondre"; exit $UNKNOWN; fi
            echo "CRITICAL - ${prefixe} : aucune réponse SNMP (équipement arrêté, communauté ou clé refusée, accès filtré)"; exit $CRITICAL ;;
        *"nknown user name"*|*uthentication*|*ecryption*|*"nsupported security level"*|*authorizationError*|*passphrase*|*USM*)
            echo "UNKNOWN - ${prefixe} : compte SNMPv3 refusé (${motif_snmp})"; exit $UNKNOWN ;;
    esac
    echo "UNKNOWN - ${prefixe} : lecture SNMP impossible (${motif_snmp})"
    exit $UNKNOWN
}

# Remet sur une seule ligne les chaînes longues, que net-snmp coupe tous les 16 octets
recoller() {
    local -n texte_recolle=$1
    texte_recolle=${texte_recolle//$'\n'./$'\x1e'.}
    texte_recolle=${texte_recolle//$'\n'/ }
    texte_recolle=${texte_recolle//$'\x1e'/$'\n'}
}

# Retire les guillemets d'une chaîne et la décode de l'hexadécimal ; $2 = brut
# garde l'hexadécimal sans espace. Les nombres ne sont pas touchés
decoder() {
    local -n valeur_decodee=$1
    [[ "$valeur_decodee" == \"*\"* ]] || return 0
    local hexa=${valeur_decodee//\"/}
    if [[ "${2:-}" == "brut" ]]; then valeur_decodee=${hexa// /}; return 0; fi
    hexa=" ${hexa//  / }"
    hexa=${hexa% }
    hexa=${hexa// 00/}
    printf -v valeur_decodee '%b' "${hexa// /\\x}"
    valeur_decodee=${valeur_decodee//[$'\n\r\t|']/ }
    valeur_decodee=${valeur_decodee%"${valeur_decodee##*[! ]}"}
}

# Lit des valeurs isolées : « nom OID nom OID… » ; un objet absent laisse la
# variable vide. Les chaînes sont demandées en hexadécimal puis décodées : sans
# cela, un nom accentué reviendrait illisible
lire_snmp() {
    local -A noms_snmp=()
    local contenu_snmp retour_snmp cle_snmp valeur_snmp
    local -a oids_snmp=()
    while (( $# > 1 )); do
        printf -v "$1" '%s' ""
        noms_snmp[".$2"]=$1
        oids_snmp+=(".$2")
        shift 2
    done
    verifier_budget
    contenu_snmp=$(snmpget "${options_snmp[@]}" "$cible" "${oids_snmp[@]}" 2>"${dossier}/erreurs")
    retour_snmp=$?
    # En SNMP v1, un objet absent est une erreur ; les autres valeurs restent bonnes
    (( retour_snmp != 0 )) && ! grep -q 'noSuchName' "${dossier}/erreurs" && echec_snmp
    recoller contenu_snmp
    while read -r cle_snmp valeur_snmp; do
        [[ -n "$cle_snmp" && -n "${noms_snmp[$cle_snmp]:-}" && "$valeur_snmp" != "No "* ]] || continue
        decoder valeur_snmp
        printf -v "${noms_snmp[$cle_snmp]}" '%s' "$valeur_snmp"
    done <<< "$contenu_snmp"
}

# L'équipement répond, mais sans les objets attendus : jamais un OK
non_exposee() {
    echo "UNKNOWN - ${prefixe} : objets SNMP introuvables, $1 (modèle, version ou vue SNMP à vérifier)"
    exit $UNKNOWN
}

# Comme comparer, pour une valeur dont la baisse est à signaler
comparer_bas() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 <= c + 0) ? 2 : (w != "" && v + 0 <= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Quotient de $1 par $2, à une décimale
diviser() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", a / b }'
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
    texte=$(tr '\n|' ' /' <<< "$texte" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

# Équipement joignable ? Une valeur absente ensuite n'est plus une panne réseau
lire_snmp duree_marche 1.3.6.1.2.1.1.3.0
snmp_joint=1

readonly ONDULEUR="1.3.6.1.4.1.318.1.1.1"

lire_snmp sortie "$ONDULEUR.4.1.1.0" etat_batterie "$ONDULEUR.2.1.1.0" autonomie "$ONDULEUR.2.2.3.0" remplacer "$ONDULEUR.2.2.4.0" \
    batterie_fine "$ONDULEUR.2.3.1.0" batterie "$ONDULEUR.2.2.1.0" charge_fine "$ONDULEUR.4.3.3.0" charge "$ONDULEUR.4.2.3.0" \
    temperature_fine "$ONDULEUR.2.3.2.0" temperature "$ONDULEUR.2.2.2.0" essai "$ONDULEUR.7.2.3.0" modele "$ONDULEUR.1.1.1.0" tension_fine "$ONDULEUR.3.3.1.0"
[[ -z "$sortie" ]] && non_exposee "PowerNet-MIB (carte réseau APC)"

# Valeurs au dixième quand la carte les donne
[[ -n "$batterie_fine" ]] && batterie=$(diviser "$batterie_fine" 10)
[[ -n "$charge_fine" ]] && charge=$(diviser "$charge_fine" 10)
[[ -n "$temperature_fine" ]] && temperature=$(diviser "$temperature_fine" 10)

regime="sur secteur"
case $sortie in
    2|4|12|13|14) ;;
    3) regime="sur batterie"; signaler $WARNING "onduleur sur batterie" ;;
    15) regime="autotest en cours" ;;
    6|9|10|16) regime="en contournement"; signaler $WARNING "onduleur en contournement : charge non protégée" ;;
    7) regime="arrêté"; signaler $CRITICAL "sortie de l'onduleur coupée" ;;
    5|11) regime="en veille"; signaler $WARNING "onduleur en veille, attend le retour du secteur" ;;
    8) regime="en redémarrage"; signaler $WARNING "onduleur en redémarrage" ;;
    *) regime="régime ${sortie}"; signaler $UNKNOWN "régime de l'onduleur inconnu (${sortie})" ;;
esac
case ${etat_batterie:-2} in
    2) ;;
    3) signaler $CRITICAL "batterie faible" ;;
    4) signaler $CRITICAL "batterie en défaut" ;;
    5) signaler $CRITICAL "batterie absente" ;;
    *) signaler $UNKNOWN "état de la batterie inconnu" ;;
esac
[[ "$remplacer" == "2" ]] && signaler $WARNING "batterie à remplacer"
[[ "$essai" == "2" ]] && signaler $WARNING "dernier autotest échoué"

if [[ -n "$autonomie" ]]; then
    minutes=$((autonomie / 6000))
    comparer_bas "$minutes" "$autonomie_warn" "$autonomie_crit" "autonomie de ${minutes} min"
    mesure autonomie "$((autonomie / 100))" s
fi
if [[ -n "$batterie" ]]; then
    comparer_bas "$batterie" "$batterie_warn" "$batterie_crit" "batterie à ${batterie} %"
    mesure batterie "$batterie" %
fi
if [[ -n "$charge" ]]; then
    comparer "$charge" "$charge_warn" "$charge_crit" "charge en sortie à ${charge} %"
    mesure charge "$charge" % "$charge_warn" "$charge_crit"
fi
if [[ -n "$temperature" ]]; then
    comparer "$temperature" "$temperature_warn" "" "température interne de ${temperature} °C"
    mesure temperature "$temperature" "" "$temperature_warn"
fi
[[ -n "$tension_fine" ]] && mesure tension_entree "$(diviser "$tension_fine" 10)"
conclure "${regime}, batterie ${batterie:-?} %, autonomie ${minutes:-?} min, charge ${charge:-?} %${modele:+, ${modele}}"
