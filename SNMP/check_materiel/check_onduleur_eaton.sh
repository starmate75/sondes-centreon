#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_onduleur_eaton.sh
# Description : Surveille un onduleur Eaton (Powerware) par sa carte réseau en
#               SNMP : alimentation, batterie, autonomie, charge et alarmes
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_onduleur_eaton.sh <ip> [-p <n>] [-C <valeur>]
#               [-v <valeur>] [-F <valeur>] [-a <n>] [-A <n>] [-l <n>] [-L <n>]
#               [-b <n>] [-B <n>] [-T <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Lit la XUPS-MIB des gammes Eaton. Les modèles d'origine MGE ne donnent que la
# MIB normalisée : les surveiller avec check_onduleur_snmp.sh.
#
# Contrôles :
#   - Sur batterie → WARNING, CRITICAL quand l'autonomie ou la charge passe
#     sous son seuil
#   - Contournement → WARNING ; aucune sortie → CRITICAL
#   - Batterie débranchée, en défaut ou absente → CRITICAL ; vieillie ou à
#     vérifier → WARNING
#   - Alarmes actives : panne interne, ventilateur, chargeur, surcharge…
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
#   ./check_onduleur_eaton.sh 192.0.2.10
#
#   Autonomie exigée d'une demi-heure :
#   ./check_onduleur_eaton.sh 192.0.2.10 -a 45 -A 30
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_onduleur_eaton.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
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
  -T  Température ambiante en °C, WARNING (défaut 40)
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

prefixe="Onduleur Eaton ${hote}"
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

# Lit une colonne dans le tableau associatif nommé $1, par index de ligne ; $2 :
# OID ; $3 = brut pour garder les octets en hexadécimal. Rend 1 si elle est vide
lire_table() {
    unset "$1"
    declare -gA "$1=()"
    local -n table_lue=$1
    local contenu_snmp cle_snmp valeur_snmp
    verifier_budget
    contenu_snmp=$("$parcours_snmp" "${options_snmp[@]}" -Cc "$cible" ".$2" 2>"${dossier}/erreurs") || echec_snmp
    recoller contenu_snmp
    while read -r cle_snmp valeur_snmp; do
        [[ "$cle_snmp" == ".$2."* && "$valeur_snmp" != "No "* ]] || continue
        decoder valeur_snmp "${3:-}"
        table_lue["${cle_snmp#".$2."}"]=$valeur_snmp
    done <<< "$contenu_snmp"
    (( ${#table_lue[@]} > 0 ))
}

# Index d'un tableau associatif dans l'ordre des OID, un par ligne
index_tries() {
    local -n table_triee=$1
    (( ${#table_triee[@]} > 0 )) && printf '%s\n' "${!table_triee[@]}" | sort -V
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

readonly XUPS="1.3.6.1.4.1.534.1"

lire_snmp source "$XUPS.4.5.0" autonomie "$XUPS.2.1.0" batterie "$XUPS.2.4.0" regime_batterie "$XUPS.2.5.0" en_defaut "$XUPS.2.7.0" absente "$XUPS.2.8.0" \
    vieillie "$XUPS.2.9.0" charge "$XUPS.4.1.0" temperature "$XUPS.6.1.0" modele "$XUPS.1.2.0"
[[ -z "$source" ]] && non_exposee "XUPS-MIB (essayer check_onduleur_snmp.sh)"

regime="sur secteur"
case $source in
    3|6|7|8|9|10|12) ;;
    5) regime="sur batterie"; signaler $WARNING "onduleur sur batterie" ;;
    4|11) regime="en contournement"; signaler $WARNING "onduleur en contournement : charge non protégée" ;;
    2) regime="arrêté"; signaler $CRITICAL "aucune tension en sortie" ;;
    *) regime="régime ${source}"; signaler $UNKNOWN "régime de l'onduleur inconnu (${source})" ;;
esac
[[ "$regime_batterie" == "6" ]] && signaler $CRITICAL "batterie débranchée"
[[ "$regime_batterie" == "8" ]] && signaler $WARNING "batterie à vérifier"
[[ "$en_defaut" == "1" ]] && signaler $CRITICAL "batterie en défaut"
[[ "$absente" == "1" ]] && signaler $CRITICAL "batterie absente"
[[ "$vieillie" == "1" ]] && signaler $WARNING "batterie en fin de vie"

# Chaque alarme active pointe vers son nom dans la MIB : dernier nombre de l'OID.
# Les états déjà dits plus haut (batterie, contournement) sont passés
declare -A noms_alarme=([4]="batterie faible" [7]="surcharge en sortie" [8]="panne interne" [9]="batterie déchargée" [10]="onduleur interne en panne" [12]="contournement indisponible" [14]="défaut d'entrée" [15]="alarme du bâtiment" [16]="arrêt imminent" [23]="batterie défectueuse" [27]="arrêt programmé" [29]="température ambiante anormale" [31]="surchauffe" [32]="chargeur en panne" [33]="ventilateur en panne" [34]="fusible coupé" [42]="sortie hors tolérance" [51]="sortie non protégée")
alarmes_vues=0
if lire_table alarmes "$XUPS.7.2.1.2"; then
    while read -r ligne; do
        alarmes_vues=$((alarmes_vues + 1))
        code=${alarmes[$ligne]##*.}
        [[ -n "${noms_alarme[$code]:-}" ]] || continue
        gravite=$WARNING
        [[ "$code" =~ ^(4|7|8|9|10|16|23|32|33|34|42)$ ]] && gravite=$CRITICAL
        signaler "$gravite" "${noms_alarme[$code]}"
    done < <(index_tries alarmes)
fi

if (( ${autonomie:-0} > 0 )); then
    minutes=$((autonomie / 60))
    comparer_bas "$minutes" "$autonomie_warn" "$autonomie_crit" "autonomie de ${minutes} min"
    mesure autonomie "$autonomie" s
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
    comparer "$temperature" "$temperature_warn" "" "température ambiante de ${temperature} °C"
    mesure temperature "$temperature" "" "$temperature_warn"
fi
mesure alarmes "$alarmes_vues"
conclure "${regime}, batterie ${batterie:-?} %, autonomie ${minutes:-?} min, charge ${charge:-?} %${modele:+, ${modele}}"
