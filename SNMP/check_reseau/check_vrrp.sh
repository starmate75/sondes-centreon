#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vrrp.sh
# Description : Surveille en SNMP les groupes de passerelle redondante VRRP (v2
#               et v3) et HSRP d'un routeur ou commutateur
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_vrrp.sh <ip> [-p <n>] [-C <valeur>] [-v <valeur>]
#               [-F <valeur>] [-r <valeur>] [-n <n>] [-E <valeur>] [-f <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La bascule d'une passerelle est faite pour passer inaperçue. Sans
# supervision, le routeur principal peut rester en panne des semaines.
#
# Contrôles :
#   - Groupe qui n'a pas pu démarrer (interface coupée, adresse absente) →
#     CRITICAL
#   - Rôle différent de celui attendu → WARNING
#   - Changement de rôle depuis moins de « fenetre » minutes → WARNING
#   - Groupe HSRP sans routeur de secours → WARNING
#   - Moins de groupes que le minimum → CRITICAL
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
#   ./check_vrrp.sh 192.0.2.10
#
#   Routeur principal : il doit tenir toutes les passerelles :
#   ./check_vrrp.sh 192.0.2.10 -r maitre
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vrrp.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=161
communaute="public"
version="2c"
fichier_snmp=""
role=""
minimum=1
exclusion=""
fenetre=60
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de l'équipement (premier argument)
  -p  Port (défaut 161)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c ou 3 (défaut 2c)
  -F  Fichier d'identifiants SNMP : communauté ou compte SNMPv3
  -r  Rôle attendu de tous les groupes : maitre ou secours (défaut : aucun)
  -n  Nombre minimum de groupes actifs (défaut 1)
  -E  Expression régulière des groupes à ignorer, sur le libellé affiché
  -f  Durée en minutes pendant laquelle une bascule reste signalée (défaut 60)
  -t  Délai maximum par requête en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:v:F:r:n:E:f:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        F) fichier_snmp="$OPTARG" ;;
        r) role="$OPTARG" ;;
        n) minimum="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port minimum fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snmpget snmpbulkwalk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="VRRP et HSRP ${hote}"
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
memoires=()
fichier_memoire="/var/tmp/check_vrrp_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").memoire"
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

# Retient la valeur $2 de la clé $1 d'un passage à l'autre. Range dans
# « ancienne » la valeur précédente si elle a changé depuis moins de « fenetre »
# minutes, sinon une chaîne vide
changement() {
    local cle_vue valeur_vue avant_vue date_vue reste_vu
    ancienne=""
    while IFS="$SEP" read -r cle_vue valeur_vue avant_vue date_vue; do
        [[ "$cle_vue" == "$1" ]] || continue
        if [[ "$valeur_vue" != "$2" ]]; then avant_vue=$valeur_vue; date_vue=$(date +%s); fi
        [[ -n "$avant_vue" ]] && (( $(date +%s) - ${date_vue:-0} <= fenetre * 60 )) && ancienne=$avant_vue
        reste_vu="${avant_vue}${SEP}${date_vue}"
    done < <(cat "$fichier_memoire" 2>/dev/null)
    memoires+=("$1${SEP}$2${SEP}${reste_vu:-${SEP}}")
}

# Écrit les valeurs retenues par changement
memoriser() {
    local provisoire
    provisoire=$(mktemp "${fichier_memoire}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_memoire")"; exit $UNKNOWN; }
    printf '%s\n' "${memoires[@]}" > "$provisoire"
    mv -f "$provisoire" "$fichier_memoire"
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

[[ -z "$role" || "$role" =~ ^(maitre|secours)$ ]] || { echo "UNKNOWN - Rôle attendu : maitre ou secours"; exit $UNKNOWN; }
readonly HSRP="1.3.6.1.4.1.9.9.106.1.2.1.1"

lire_table noms 1.3.6.1.2.1.31.1.1.1.1
groupes=0
maitres=0
exposes=0
bascules=0
# Traite un groupe : $1 = libellé, $2 = rôle (maitre, secours ou arret), $3 = complément
traiter() {
    exposes=$((exposes + 1))
    [[ -n "$exclusion" && "$1" =~ $exclusion ]] && return
    changement "$1" "$2"
    if [[ "$2" == "arret" ]]; then
        signaler $CRITICAL "$1 : groupe à l'arrêt${3:+ ($3)}"
        return
    fi
    groupes=$((groupes + 1))
    [[ "$2" == "maitre" ]] && maitres=$((maitres + 1))
    [[ -n "$role" && "$2" != "$role" ]] && signaler $WARNING "$1 : rôle $2, ${role} attendu"
    if [[ -n "$ancienne" ]]; then bascules=$((bascules + 1)); signaler $WARNING "$1 : bascule récente, ${ancienne} → $2"; fi
}

if lire_table etats_v2 1.3.6.1.2.1.68.1.3.1.3; then
    lire_table admin_v2 1.3.6.1.2.1.68.1.3.1.4
    while read -r ligne; do
        # Arrêté par configuration : hors de cause
        [[ "${admin_v2[$ligne]:-1}" == "2" ]] && { exposes=$((exposes + 1)); continue; }
        roles_vrrp=("" arret secours maitre)
        traiter "VRRP ${ligne##*.} sur ${noms[${ligne%%.*}]:-interface ${ligne%%.*}}" "${roles_vrrp[${etats_v2[$ligne]}]:-arret}" "initialisation"
    done < <(index_tries etats_v2)
fi
if lire_table etats_v3 1.3.6.1.2.1.207.1.1.1.1.6; then
    while read -r ligne; do
        IFS=. read -r interface groupe famille _ <<< "$ligne"
        roles_vrrp=("" arret secours maitre)
        traiter "VRRPv3 ${groupe} IPv$((${famille:-1} == 2 ? 6 : 4)) sur ${noms[$interface]:-interface $interface}" "${roles_vrrp[${etats_v3[$ligne]}]:-arret}" "initialisation"
    done < <(index_tries etats_v3)
fi
if lire_table etats_hsrp "$HSRP.15"; then
    lire_table virtuelles "$HSRP.11"
    lire_table secours_hsrp "$HSRP.14"
    while read -r ligne; do
        libelle="HSRP ${ligne##*.} sur ${noms[${ligne%%.*}]:-interface ${ligne%%.*}}"
        [[ -n "${virtuelles[$ligne]:-}" ]] && libelle+=" (${virtuelles[$ligne]})"
        case ${etats_hsrp[$ligne]} in
            6)  traiter "$libelle" maitre ""
                if [[ "${secours_hsrp[$ligne]:-}" == "0.0.0.0" && ! ( -n "$exclusion" && "$libelle" =~ $exclusion ) ]]; then signaler $WARNING "${libelle} : aucun routeur de secours"; fi ;;
            3|4|5) traiter "$libelle" secours "" ;;
            *) traiter "$libelle" arret "état $([[ "${etats_hsrp[$ligne]}" == "2" ]] && echo learn || echo initial)" ;;
        esac
    done < <(index_tries etats_hsrp)
fi
(( exposes == 0 )) && non_exposee "groupe VRRP ou HSRP"
memoriser
(( groupes < ${minimum:-0} )) && signaler $CRITICAL "${groupes} groupe(s) actif(s), ${minimum} attendu(s)"
mesure groupes "$groupes"
mesure maitres "$maitres"
mesure bascules "$bascules"
conclure "${groupes} groupe(s), maître de ${maitres}"
