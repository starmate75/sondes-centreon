#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ambiance_salle.sh
# Description : Surveille en SNMP la température et l'humidité d'une salle ou
#               d'une baie, par les capteurs APC, NetBotz, Raritan et HW group
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_ambiance_salle.sh <ip> [-p <n>] [-C <valeur>]
#               [-v <valeur>] [-F <valeur>] [-w <n>] [-c <n>] [-b <n>] [-B <n>]
#               [-u <n>] [-U <n>] [-s <n>] [-S <n>] [-i <valeur>] [-E <valeur>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Reconnaît seule l'équipement : carte d'environnement ou onduleur APC avec
# sonde AP9335, NetBotz, bandeau Raritan, boîtiers HWg-STE, STE2 et Poseidon.
#
# Seuils par défaut pour l'air froid d'une salle : exclure les capteurs placés
# derrière les serveurs, ou leur donner un service à part.
#
# Contrôles :
#   - Température et humidité de chaque capteur, hautes et basses
#   - Capteur débranché ou en défaut → WARNING
#   - Aucun capteur lu → UNKNOWN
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
#   ./check_ambiance_salle.sh 192.0.2.10
#
#   Allée froide seulement :
#   ./check_ambiance_salle.sh 192.0.2.10 -i '^Froid'
#
#   Allée chaude, avec ses propres seuils :
#   ./check_ambiance_salle.sh 192.0.2.10 -i '^Chaud' -w 40 -c 45
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_ambiance_salle.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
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
chaud_warn=28
chaud_crit=32
froid_warn=15
froid_crit=10
humide_warn=70
humide_crit=80
sec_warn=20
sec_crit=""
capteurs_suivis=""
exclusion=""
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de l'équipement (premier argument)
  -p  Port (défaut 161)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c ou 3 (défaut 2c)
  -F  Fichier d'identifiants SNMP : communauté ou compte SNMPv3
  -w  Température haute en °C, WARNING (défaut 28)
  -c  Température haute en °C, CRITICAL (défaut 32)
  -b  Température basse en °C, WARNING (défaut 15)
  -B  Température basse en °C, CRITICAL (défaut 10)
  -u  Humidité haute en %, WARNING (défaut 70)
  -U  Humidité haute en %, CRITICAL (défaut 80)
  -s  Humidité basse en %, WARNING (défaut 20)
  -S  Humidité basse en %, CRITICAL (défaut : aucun)
  -i  Expression régulière des capteurs à suivre (défaut : tous)
  -E  Expression régulière des capteurs à ignorer
  -t  Délai maximum par requête en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:v:F:w:c:b:B:u:U:s:S:i:E:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        F) fichier_snmp="$OPTARG" ;;
        w) chaud_warn="$OPTARG" ;;
        c) chaud_crit="$OPTARG" ;;
        b) froid_warn="$OPTARG" ;;
        B) froid_crit="$OPTARG" ;;
        u) humide_warn="$OPTARG" ;;
        U) humide_crit="$OPTARG" ;;
        s) sec_warn="$OPTARG" ;;
        S) sec_crit="$OPTARG" ;;
        i) capteurs_suivis="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port chaud_warn chaud_crit froid_warn froid_crit humide_warn humide_crit sec_warn sec_crit delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snmpget snmpbulkwalk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Ambiance ${hote}"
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

en_celsius() { LC_ALL=C awk -v f="$1" 'BEGIN { printf "%.1f", (f - 32) * 5 / 9 }'; }
nombre_capteurs=0
plus_chaud=""
# $1 = nom, $2 = grandeur (temperature ou humidite), $3 = valeur, $4 = 1 si le capteur est en défaut
juger_capteur() {
    local nom=$1
    [[ -n "$capteurs_suivis" && ! "$nom" =~ $capteurs_suivis ]] && return
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && return
    nombre_capteurs=$((nombre_capteurs + 1))
    if [[ "${4:-0}" == "1" ]]; then signaler $WARNING "capteur ${nom} débranché ou en défaut"; return; fi
    if [[ "$2" == "temperature" ]]; then
        comparer "$3" "$chaud_warn" "$chaud_crit" "${nom} : $3 °C"
        comparer_bas "$3" "$froid_warn" "$froid_crit" "${nom} : $3 °C"
        mesure "temperature_${nom// /_}" "$3" "" "$chaud_warn" "$chaud_crit"
        if [[ -z "$plus_chaud" || "$(LC_ALL=C awk -v a="$3" -v b="${plus_chaud:-0}" 'BEGIN { print (a > b) }')" == "1" ]]; then plus_chaud=$3; nom_chaud=$nom; fi
    else
        comparer "$3" "$humide_warn" "$humide_crit" "${nom} : $3 % d'humidité"
        comparer_bas "$3" "$sec_warn" "$sec_crit" "${nom} : $3 % d'humidité"
        mesure "humidite_${nom// /_}" "$3" % "$humide_warn" "$humide_crit"
    fi
}

# APC, boîtier de surveillance (EMS)
readonly APC="1.3.6.1.4.1.318.1.1"
if lire_table temperatures "$APC.10.3.13.1.1.3"; then
    lire_table noms "$APC.10.3.13.1.1.2"
    lire_table humidites "$APC.10.3.13.1.1.6"
    lire_table liaisons "$APC.10.3.13.1.1.10"
    lire_snmp unite "$APC.10.3.12.11.0"
    while read -r ligne; do
        # Emplacement sans sonde : liaison jamais établie
        [[ "${liaisons[$ligne]:-2}" == "1" ]] && continue
        perdu=0
        [[ "${liaisons[$ligne]:-2}" == "3" ]] && perdu=1
        nom=${noms[$ligne]:-sonde $ligne}
        valeur=${temperatures[$ligne]}
        [[ "$unite" == "2" ]] && valeur=$(en_celsius "$valeur")
        juger_capteur "$nom" temperature "$valeur" "$perdu"
        (( ${humidites[$ligne]:--1} > 0 )) && juger_capteur "$nom" humidite "${humidites[$ligne]}" "$perdu"
    done < <(index_tries temperatures)
fi
# APC, port universel des cartes AP9641, AP9643 et suivantes
if lire_table temperatures "$APC.25.1.2.1.6"; then
    lire_table noms "$APC.25.1.2.1.3"
    lire_table humidites "$APC.25.1.2.1.7"
    lire_table liaisons "$APC.25.1.2.1.10"
    while read -r ligne; do
        [[ "${liaisons[$ligne]:-2}" == "1" ]] && continue
        perdu=0
        [[ "${liaisons[$ligne]:-2}" == "3" ]] && perdu=1
        nom=${noms[$ligne]:-port ${ligne%%.*}}
        juger_capteur "$nom" temperature "${temperatures[$ligne]}" "$perdu"
        (( ${humidites[$ligne]:--1} > 0 )) && juger_capteur "$nom" humidite "${humidites[$ligne]}"
    done < <(index_tries temperatures)
fi
# APC, sonde de la carte AP9631 d'un onduleur
if lire_table temperatures "$APC.10.2.3.2.1.4"; then
    lire_table noms "$APC.10.2.3.2.1.2"
    lire_table humidites "$APC.10.2.3.2.1.6"
    lire_table unites "$APC.10.2.3.2.1.5"
    lire_table liaisons "$APC.10.2.3.2.1.3"
    while read -r ligne; do
        [[ "${liaisons[$ligne]:-2}" == "1" ]] && continue
        nom=${noms[$ligne]:-sonde $ligne}
        valeur=${temperatures[$ligne]}
        [[ "${unites[$ligne]:-1}" == "2" ]] && valeur=$(en_celsius "$valeur")
        juger_capteur "$nom" temperature "$valeur"
        (( ${humidites[$ligne]:--1} > 0 )) && juger_capteur "$nom" humidite "${humidites[$ligne]}"
    done < <(index_tries temperatures)
fi
# NetBotz, anciens (5528) et 750 (52674) : mêmes tables
for racine_netbotz in 1.3.6.1.4.1.5528.100.4.1 1.3.6.1.4.1.52674.500.4.1; do
    for genre in "1:temperature" "2:humidite"; do
        lire_table dixiemes "${racine_netbotz}.${genre%%:*}.1.2" || continue
        lire_table textes "${racine_netbotz}.${genre%%:*}.1.7"
        lire_table noms "${racine_netbotz}.${genre%%:*}.1.4"
        lire_table ports_capteur "${racine_netbotz}.${genre%%:*}.1.6"
        while read -r ligne; do
            nom=${noms[$ligne]:-capteur $ligne}
            [[ -n "${ports_capteur[$ligne]:-}" ]] && nom+=" (${ports_capteur[$ligne]})"
            # Le texte est vide quand le capteur ne répond plus
            valeur=${textes[$ligne]:-}
            if [[ "$valeur" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then juger_capteur "$nom" "${genre#*:}" "$valeur"
            else juger_capteur "$nom" "${genre#*:}" "" 1; fi
        done < <(index_tries dixiemes)
    done
done
# Raritan : capteurs branchés sur un bandeau
readonly RARITAN="1.3.6.1.4.1.13742.6"
if lire_table genres "$RARITAN.3.6.3.1.2"; then
    lire_table noms "$RARITAN.3.6.3.1.4"
    lire_table unites "$RARITAN.3.6.3.1.16"
    lire_table decimales "$RARITAN.3.6.3.1.17"
    lire_table etats_capteur "$RARITAN.5.5.3.1.3"
    lire_table valeurs "$RARITAN.5.5.3.1.4"
    while read -r ligne; do
        case ${genres[$ligne]} in 10) genre=temperature ;; 11) genre=humidite ;; *) continue ;; esac
        nom=${noms[$ligne]:-capteur $ligne}
        if [[ "${etats_capteur[$ligne]:--1}" == "-1" || -z "${valeurs[$ligne]:-}" ]]; then juger_capteur "$nom" "$genre" "" 1; continue; fi
        valeur=$(LC_ALL=C awk -v v="${valeurs[$ligne]}" -v d="${decimales[$ligne]:-0}" -v u="${unites[$ligne]:-7}" 'BEGIN { v /= 10 ^ d; if (u == 14) v = (v - 32) * 5 / 9; printf "%.1f", v }')
        juger_capteur "$nom" "$genre" "$valeur"
    done < <(index_tries genres)
fi
# HW group : STE, STE2 puis Poseidon, dont les colonnes et les unités diffèrent
for modele in "1.3.6.1.4.1.21796.4.1.3.1:3:5:7:1:4:2" "1.3.6.1.4.1.21796.4.9.3.1:3:5:7:1:4:2" "1.3.6.1.4.1.21796.3.3.3.1:4:6:9:0:3:1"; do
    IFS=: read -r racine_hwg col_etat col_valeur col_unite celsius relative fahrenheit <<< "$modele"
    lire_table dixiemes "${racine_hwg}.${col_valeur}" || continue
    lire_table noms "${racine_hwg}.2"
    lire_table etats_capteur "${racine_hwg}.${col_etat}"
    lire_table unites "${racine_hwg}.${col_unite}"
    while read -r ligne; do
        unite=${unites[$ligne]:-}
        valeur=$(diviser "${dixiemes[$ligne]}" 10)
        case $unite in
            "$celsius") genre=temperature ;;
            "$fahrenheit") genre=temperature; valeur=$(en_celsius "$valeur") ;;
            "$relative") genre=humidite ;;
            *) continue ;;
        esac
        perdu=0
        [[ "${etats_capteur[$ligne]:-1}" == "0" ]] && perdu=1
        juger_capteur "${noms[$ligne]:-capteur $ligne}" "$genre" "$valeur" "$perdu"
    done < <(index_tries dixiemes)
done

(( nombre_capteurs == 0 )) && non_exposee "capteur de température ou d'humidité reconnu"
conclure "${nombre_capteurs} mesure(s) dans les limites${plus_chaud:+, au plus chaud ${plus_chaud} °C (${nom_chaud})}"
