#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_paloalto_sante.sh
# Description : Surveille la santé d'un pare-feu Palo Alto en SNMP :
#               processeurs de gestion et de trafic, table de sessions, tampons
#               et partitions
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_paloalto_sante.sh <ip> [-p <n>] [-C <valeur>]
#               [-v <valeur>] [-F <valeur>] [-u <n>] [-U <n>] [-x <n>] [-X <n>]
#               [-s <n>] [-S <n>] [-d <n>] [-D <n>] [-b <n>] [-B <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le plan de gestion monte à 100 % pendant une validation ou un rapport sans
# gêner le trafic : il n'alerte qu'en WARNING. Le plan de trafic, lui, perd des
# paquets.
#
# La mémoire du plan de gestion est mesurée sans seuil : PAN-OS l'occupe en
# grande partie en temps normal.
#
# Contrôles :
#   - Processeur de gestion et processeurs de trafic
#   - Table de sessions, en part de sa capacité
#   - Tampons et descripteurs de paquets : leur saturation annonce la perte de
#     trafic
#   - Remplissage des partitions (journaux, configuration, système)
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
#   ./check_paloalto_sante.sh 192.0.2.10
#
#   Seuils serrés sur le trafic :
#   ./check_paloalto_sante.sh 192.0.2.10 -x 60 -X 80
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_paloalto_sante.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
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
gestion_warn=90
gestion_crit=""
trafic_warn=75
trafic_crit=90
sessions_warn=80
sessions_crit=90
disque_warn=85
disque_crit=95
tampon_warn=70
tampon_crit=90
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de l'équipement (premier argument)
  -p  Port (défaut 161)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c ou 3 (défaut 2c)
  -F  Fichier d'identifiants SNMP : communauté ou compte SNMPv3
  -u  Processeur de gestion en %, WARNING (défaut 90)
  -U  Processeur de gestion en %, CRITICAL (défaut : aucun)
  -x  Processeur de trafic en %, WARNING (défaut 75)
  -X  Processeur de trafic en %, CRITICAL (défaut 90)
  -s  Table de sessions en %, WARNING (défaut 80)
  -S  Table de sessions en %, CRITICAL (défaut 90)
  -d  Partitions en %, WARNING (défaut 85)
  -D  Partitions en %, CRITICAL (défaut 95)
  -b  Tampons et descripteurs de paquets en %, WARNING (défaut 70)
  -B  Tampons et descripteurs de paquets en %, CRITICAL (défaut 90)
  -t  Délai maximum par requête en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:v:F:u:U:x:X:s:S:d:D:b:B:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        F) fichier_snmp="$OPTARG" ;;
        u) gestion_warn="$OPTARG" ;;
        U) gestion_crit="$OPTARG" ;;
        x) trafic_warn="$OPTARG" ;;
        X) trafic_crit="$OPTARG" ;;
        s) sessions_warn="$OPTARG" ;;
        S) sessions_crit="$OPTARG" ;;
        d) disque_warn="$OPTARG" ;;
        D) disque_crit="$OPTARG" ;;
        b) tampon_warn="$OPTARG" ;;
        B) tampon_crit="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port gestion_warn gestion_crit trafic_warn trafic_crit sessions_warn sessions_crit disque_warn disque_crit tampon_warn tampon_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snmpget snmpbulkwalk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Palo Alto ${hote}"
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

readonly SESSION="1.3.6.1.4.1.25461.2.1.2.3"

lire_snmp part_sessions "$SESSION.1.0" sessions_max "$SESSION.2.0" sessions "$SESSION.3.0" version_os 1.3.6.1.4.1.25461.2.1.2.1.1.0
[[ -z "$version_os" && -z "$sessions" ]] && non_exposee "PAN-COMMON-MIB"

gestion=""
trafic=""
if lire_table charges 1.3.6.1.2.1.25.3.3.1.2; then
    lire_table processeurs 1.3.6.1.2.1.25.3.2.1.3
    while read -r ligne; do
        nom=${processeurs[$ligne]:-processeur $ligne}
        # Sans nom, l'ordre de PAN-OS fait foi : la gestion d'abord
        if [[ "$nom" == *[Mm]anagement* || ( -z "${processeurs[$ligne]:-}" && "$ligne" == "1" ) ]]; then
            gestion=${charges[$ligne]}
            comparer "$gestion" "$gestion_warn" "$gestion_crit" "processeur de gestion à ${gestion} %"
            mesure processeur_gestion "$gestion" % "$gestion_warn" "$gestion_crit"
        else
            comparer "${charges[$ligne]}" "$trafic_warn" "$trafic_crit" "${nom} à ${charges[$ligne]} %"
            mesure "processeur_trafic_${ligne}" "${charges[$ligne]}" % "$trafic_warn" "$trafic_crit"
            (( charges[$ligne] > ${trafic:--1} )) && trafic=${charges[$ligne]}
        fi
    done < <(index_tries charges)
else
    signaler $UNKNOWN "charge des processeurs non exposée"
fi

if (( ${sessions_max:-0} > 0 )); then
    # Le pourcentage donné par PAN-OS est arrondi à l'entier inférieur
    part_sessions=$(pourcent "${sessions:-0}" "$sessions_max")
    mesure sessions "${sessions:-0}"
fi
if [[ -n "$part_sessions" ]]; then
    comparer "$part_sessions" "$sessions_warn" "$sessions_crit" "table de sessions à ${part_sessions} %"
    mesure table_sessions "$part_sessions" % "$sessions_warn" "$sessions_crit"
fi

lire_table volumes 1.3.6.1.2.1.25.2.3.1.3
lire_table tailles 1.3.6.1.2.1.25.2.3.1.5
lire_table occupations 1.3.6.1.2.1.25.2.3.1.6
plus_plein=0
while read -r ligne; do
    [[ -z "$ligne" ]] && continue
    (( ${tailles[$ligne]:-0} > 0 )) || continue
    part=$(pourcent "${occupations[$ligne]:-0}" "${tailles[$ligne]}")
    nom=${volumes[$ligne]}
    court=$(sed 's/^Slot-\([0-9]*\) /s\1_/; s/Data Processor-/dp/; s/Management //; s/ /_/g' <<< "$nom")
    case $nom in
        *Partition*)
            comparer "$part" "$disque_warn" "$disque_crit" "${nom} à ${part} %"
            mesure "$court" "$part" % "$disque_warn" "$disque_crit"
            (( ${part%.*} > plus_plein )) && plus_plein=${part%.*} ;;
        *Buffers*|*Descriptors*)
            comparer "$part" "$tampon_warn" "$tampon_crit" "${nom} à ${part} %"
            mesure "$court" "$part" % "$tampon_warn" "$tampon_crit" ;;
        *) mesure "$court" "$part" % ;;
    esac
done < <(index_tries volumes)

conclure "gestion ${gestion:-?} %, trafic ${trafic:-?} %, sessions ${part_sessions:-?} %, partition la plus pleine ${plus_plein} %${version_os:+, PAN-OS ${version_os}}"
