#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cisco_sante.sh
# Description : Surveille la santé d'un équipement Cisco (IOS, IOS-XE, NX-OS)
#               en SNMP : processeur, mémoire, température, ventilateurs et
#               alimentations
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_cisco_sante.sh <ip> [-p <n>] [-C <valeur>]
#               [-v <valeur>] [-F <valeur>] [-u <n>] [-U <n>] [-m <n>] [-M <n>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La zone lsmpi_io d'IOS-XE est pleine à 99 % par construction : elle est
# ignorée d'office.
#
# Contrôles :
#   - Processeur, moyenne sur 5 minutes de chaque carte de supervision
#   - Zones de mémoire, en part occupée
#   - Température, ventilateurs et alimentations selon l'équipement lui-même :
#     WARNING, ou CRITICAL s'il le juge critique, arrêté ou en panne
#   - Un emplacement vide n'est pas une panne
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
#   ./check_cisco_sante.sh 192.0.2.10
#
#   Alimentation de secours débranchée volontairement :
#   ./check_cisco_sante.sh 192.0.2.10 -E 'lsmpi|Power Supply 2'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_cisco_sante.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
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
cpu_warn=80
cpu_crit=95
memoire_warn=85
memoire_crit=95
exclusion="lsmpi|reserve"
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de l'équipement (premier argument)
  -p  Port (défaut 161)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c ou 3 (défaut 2c)
  -F  Fichier d'identifiants SNMP : communauté ou compte SNMPv3
  -u  Processeur sur 5 minutes en %, WARNING (défaut 80)
  -U  Processeur sur 5 minutes en %, CRITICAL (défaut 95)
  -m  Zones de mémoire en %, WARNING (défaut 85)
  -M  Zones de mémoire en %, CRITICAL (défaut 95)
  -E  Expression régulière des zones de mémoire et organes à ignorer (défaut
      lsmpi|reserve)
  -t  Délai maximum par requête en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:v:F:u:U:m:M:E:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        F) fichier_snmp="$OPTARG" ;;
        u) cpu_warn="$OPTARG" ;;
        U) cpu_crit="$OPTARG" ;;
        m) memoire_warn="$OPTARG" ;;
        M) memoire_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port cpu_warn cpu_crit memoire_warn memoire_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snmpget snmpbulkwalk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Cisco ${hote}"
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

# Part de $1 dans $2, en pourcentage à une décimale
pourcent() {
    LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", (b > 0) ? a * 100 / b : 0 }'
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

readonly CISCO="1.3.6.1.4.1.9.9"

retenu() { [[ -z "$exclusion" || ! "$1" =~ $exclusion ]]; }
lire_table noms_physiques 1.3.6.1.2.1.47.1.1.1.1.7

# Processeur : une ligne par carte de supervision ou membre de pile
cpu_max=""
if lire_table charges "$CISCO.109.1.1.1.1.8"; then
    lire_table organes "$CISCO.109.1.1.1.1.2"
    while read -r ligne; do
        nom=${noms_physiques[${organes[$ligne]:-0}]:-$ligne}
        comparer "${charges[$ligne]}" "$cpu_warn" "$cpu_crit" "processeur ${nom} à ${charges[$ligne]} %"
        mesure "processeur_${ligne}" "${charges[$ligne]}" % "$cpu_warn" "$cpu_crit"
        (( charges[$ligne] > ${cpu_max:--1} )) && cpu_max=${charges[$ligne]}
    done < <(index_tries charges)
fi

# Mémoire : ancienne table des zones, sinon celle des processeurs
memoire_max=""
if lire_table occupees "$CISCO.48.1.1.1.5"; then
    lire_table libres "$CISCO.48.1.1.1.6"
    lire_table zones "$CISCO.48.1.1.1.2"
else
    lire_table occupees "$CISCO.109.1.1.1.1.12"
    lire_table libres "$CISCO.109.1.1.1.1.13"
    lire_table zones "$CISCO.109.1.1.1.1.99"
fi
while read -r ligne; do
    [[ -z "$ligne" ]] && continue
    nom=${zones[$ligne]:-$ligne}
    total=$(LC_ALL=C awk -v a="${occupees[$ligne]}" -v b="${libres[$ligne]:-0}" 'BEGIN { printf "%.0f", a + b }')
    retenu "$nom" && (( total > 0 )) || continue
    part=$(pourcent "${occupees[$ligne]}" "$total")
    comparer "$part" "$memoire_warn" "$memoire_crit" "mémoire ${nom} à ${part} %"
    mesure "memoire_${nom// /_}" "$part" % "$memoire_warn" "$memoire_crit"
    (( ${part%.*} > ${memoire_max:--1} )) && memoire_max=${part%.*}
done < <(index_tries occupees)

# État jugé par l'équipement : $1 = texte, $2 = état de CISCO-ENVMON-MIB
organes_vus=0
juger() {
    [[ "$2" == "5" ]] && return
    organes_vus=$((organes_vus + 1))
    case $2 in
        1) ;;
        2) signaler $WARNING "$1 : seuil d'alerte de l'équipement" ;;
        3) signaler $CRITICAL "$1 : seuil critique de l'équipement" ;;
        4) signaler $CRITICAL "$1 : arrêt de protection" ;;
        *) signaler $CRITICAL "$1 : en panne" ;;
    esac
}
for famille in "3:6:température" "4:3:ventilateur" "5:3:alimentation"; do
    IFS=: read -r table colonne titre <<< "$famille"
    lire_table etats_organe "$CISCO.13.1.${table}.1.${colonne}" || continue
    lire_table noms_organe "$CISCO.13.1.${table}.1.2"
    [[ "$table" == "3" ]] && lire_table degres "$CISCO.13.1.3.1.3"
    while read -r ligne; do
        # IOS ajoute la couleur du voyant au nom du capteur
        nom=$(sed 's/, *\(GREEN\|YELLOW\|RED\)$//; s/  */ /g' <<< "${noms_organe[$ligne]:-$ligne}")
        retenu "$nom" || continue
        texte="${titre} ${nom}"
        if [[ "$table" == "3" && "${etats_organe[$ligne]}" != "5" && -n "${degres[$ligne]:-}" ]]; then
            texte+=" (${degres[$ligne]} °C)"
            mesure "temperature_${nom// /_}" "${degres[$ligne]}"
        fi
        juger "$texte" "${etats_organe[$ligne]}"
    done < <(index_tries etats_organe)
done

# Châssis et NX-OS : alimentations et ventilateurs remplaçables
if lire_table blocs "$CISCO.117.1.1.2.1.2"; then
    while read -r ligne; do
        nom=${noms_physiques[$ligne]:-bloc $ligne}
        retenu "$nom" || continue
        organes_vus=$((organes_vus + 1))
        case ${blocs[$ligne]} in
            1|2|3) ;;
            4) signaler $WARNING "${nom} : mise sous tension refusée, puissance insuffisante" ;;
            5|6|7|8|10) signaler $CRITICAL "${nom} : coupé ou en panne (état ${blocs[$ligne]})" ;;
            9) signaler $CRITICAL "${nom} : ventilateur en panne" ;;
            *) signaler $WARNING "${nom} : alimentation dégradée (état ${blocs[$ligne]})" ;;
        esac
    done < <(index_tries blocs)
fi
if lire_table tiroirs "$CISCO.117.1.4.1.1.1"; then
    while read -r ligne; do
        nom=${noms_physiques[$ligne]:-ventilateur $ligne}
        retenu "$nom" || continue
        organes_vus=$((organes_vus + 1))
        case ${tiroirs[$ligne]} in
            3) signaler $CRITICAL "${nom} : ventilateur arrêté" ;;
            4) signaler $WARNING "${nom} : ventilateur dégradé" ;;
        esac
    done < <(index_tries tiroirs)
fi

[[ -z "$cpu_max" && -z "$memoire_max" ]] && (( organes_vus == 0 )) && non_exposee "MIB Cisco (processeur, mémoire, environnement)"
[[ -z "$cpu_max" ]] && signaler $UNKNOWN "charge du processeur non exposée"
conclure "processeur ${cpu_max:-?} %, mémoire ${memoire_max:-?} %, ${organes_vus} organe(s) sans défaut"
