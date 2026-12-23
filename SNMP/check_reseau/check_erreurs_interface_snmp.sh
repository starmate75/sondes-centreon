#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_erreurs_interface_snmp.sh
# Description : Mesure en SNMP la part de trames en erreur et rejetées sur
#               chaque interface d'un équipement, sur une fenêtre glissante
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_erreurs_interface_snmp.sh <ip> [-p <n>] [-C <valeur>]
#               [-v <valeur>] [-F <valeur>] [-w <n>] [-c <n>] [-r <n>] [-R <n>]
#               [-m <n>] [-i <valeur>] [-E <valeur>] [-f <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Des erreurs trahissent un câble, un module optique ou un duplex mal négocié ;
# des rejets, une file pleine. Rapportées au trafic : cent erreurs sur un lien
# chargé ne sont rien.
#
# Contrôles :
#   - Trames en erreur, entrée et sortie, en part du trafic de l'interface
#   - Trames rejetées, entrée et sortie, en part du trafic de l'interface
#   - Interfaces actives seulement ; les agrégats et VLAN sont lus comme les
#     autres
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
#   ./check_erreurs_interface_snmp.sh 192.0.2.10
#
#   Liaisons montantes seulement :
#   ./check_erreurs_interface_snmp.sh 192.0.2.10 -i '^(Te|Po)'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_erreurs_interface_snmp.sh $HOSTADDRESS$ -C $_HOSTSNMPCOMMUNITY$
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
erreurs_warn=0.1
erreurs_crit=1
rejets_warn=1
rejets_crit=5
plancher=50
interfaces=""
exclusion=""
fenetre=30
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse de l'équipement (premier argument)
  -p  Port (défaut 161)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c ou 3 (défaut 2c)
  -F  Fichier d'identifiants SNMP : communauté ou compte SNMPv3
  -w  Trames en erreur en %, WARNING (défaut 0.1)
  -c  Trames en erreur en %, CRITICAL (défaut 1)
  -r  Trames rejetées en %, WARNING (défaut 1)
  -R  Trames rejetées en %, CRITICAL (défaut 5)
  -m  Nombre de trames fautives en dessous duquel rien n'est signalé (défaut
      50)
  -i  Expression régulière des interfaces à suivre, sur le nom ou la
      description (défaut : toutes)
  -E  Expression régulière des interfaces à ignorer
  -f  Fenêtre d'observation en minutes (défaut 30)
  -t  Délai maximum par requête en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:C:v:F:w:c:r:R:m:i:E:f:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        F) fichier_snmp="$OPTARG" ;;
        w) erreurs_warn="$OPTARG" ;;
        c) erreurs_crit="$OPTARG" ;;
        r) rejets_warn="$OPTARG" ;;
        R) rejets_crit="$OPTARG" ;;
        m) plancher="$OPTARG" ;;
        i) interfaces="$OPTARG" ;;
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
for nombre in port erreurs_warn erreurs_crit rejets_warn rejets_crit plancher fenetre delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in snmpget snmpbulkwalk; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Erreurs d'interface ${hote}"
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

readonly IFS_MIB="1.3.6.1.2.1.2.2.1"
readonly IFX="1.3.6.1.2.1.31.1.1.1"
fichier_etat="/var/tmp/check_erreurs_interface_snmp_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "${hote}_${port}").etat"

lire_table marche "$IFS_MIB.8" || non_exposee "IF-MIB"
lire_table noms "$IFX.1"
(( ${#noms[@]} > 0 )) || lire_table noms "$IFS_MIB.2"
lire_table descriptions "$IFX.18"
lire_table erreurs_entree "$IFS_MIB.14"
lire_table erreurs_sortie "$IFS_MIB.20"
lire_table rejets_entree "$IFS_MIB.13"
lire_table rejets_sortie "$IFS_MIB.19"
# Compteurs 64 bits, sinon 32 bits
lire_table trames_entree "$IFX.7" || lire_table trames_entree "$IFS_MIB.11"
lire_table trames_sortie "$IFX.11" || lire_table trames_sortie "$IFS_MIB.17"
(( ${#trames_entree[@]} > 0 && ${#erreurs_entree[@]} > 0 )) || non_exposee "compteurs d'erreurs de l'IF-MIB"

maintenant=$(date +%s)
releves=()
while read -r ligne; do
    nom=${noms[$ligne]:-interface $ligne}
    [[ "${marche[$ligne]}" == "1" && -n "${trames_entree[$ligne]:-}" ]] || continue
    [[ -n "$interfaces" ]] && ! [[ "$nom" =~ $interfaces || "${descriptions[$ligne]:-}" =~ $interfaces ]] && continue
    [[ -n "$exclusion" ]] && [[ "$nom" =~ $exclusion || "${descriptions[$ligne]:-}" =~ $exclusion ]] && continue
    releves+=("${maintenant}${SEP}${nom}${SEP}$((${erreurs_entree[$ligne]:-0} + ${erreurs_sortie[$ligne]:-0}))${SEP}$((${rejets_entree[$ligne]:-0} + ${rejets_sortie[$ligne]:-0}))${SEP}$((${trames_entree[$ligne]:-0} + ${trames_sortie[$ligne]:-0}))")
done < <(index_tries marche)
(( ${#releves[@]} > 0 )) || { signaler $UNKNOWN "aucune interface active retenue"; conclure ""; }

# Une ligne par interface : nom, erreurs, rejets et trames sur la fenêtre. Un
# compteur revenu en arrière (redémarrage, tour complet) repart de sa valeur
bilan=$(printf '%s\n' "${releves[@]}" | LC_ALL=C awk -F"$SEP" -v OFS="$SEP" -v debut=$((maintenant - fenetre * 60)) -v historique="$fichier_etat" '
    function plus(cle, valeur, t) {
        if (cle in avant && t >= debut) hausse[cle] += (valeur >= avant[cle]) ? valeur - avant[cle] : valeur
        avant[cle] = valeur
    }
    BEGIN { while ((getline ligne < historique) > 0) { split(ligne, c, FS); for (i = 3; i <= 5; i++) plus(c[2] FS i, c[i] + 0, c[1]); connu[c[2]] = 1 } }
    { for (i = 3; i <= 5; i++) plus($2 FS i, $i + 0, $1); print $2, hausse[$2 FS 3] + 0, hausse[$2 FS 4] + 0, hausse[$2 FS 5] + 0, connu[$2] + 0 }')

suivies=0
nouvelles=0
total_erreurs=0
total_rejets=0
while IFS="$SEP" read -r nom fautes rejets trames connue; do
    suivies=$((suivies + 1))
    (( connue == 0 )) && { nouvelles=$((nouvelles + 1)); continue; }
    total_erreurs=$((total_erreurs + fautes))
    total_rejets=$((total_rejets + rejets))
    if (( fautes >= ${plancher%.*} )); then
        part=$(LC_ALL=C awk -v a="$fautes" -v b="$trames" 'BEGIN { printf "%.2f", a * 100 / (a + b) }')
        comparer "$part" "$erreurs_warn" "$erreurs_crit" "${nom} : ${part} % de trames en erreur (${fautes})"
    fi
    if (( rejets >= ${plancher%.*} )); then
        part=$(LC_ALL=C awk -v a="$rejets" -v b="$trames" 'BEGIN { printf "%.2f", a * 100 / (a + b) }')
        comparer "$part" "$rejets_warn" "$rejets_crit" "${nom} : ${part} % de trames rejetées (${rejets})"
    fi
done <<< "$bilan"
mesure erreurs "$total_erreurs"
mesure rejets "$total_rejets"

# Garder la fenêtre, plus le dernier relevé qui la précède
provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
{
    awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
        $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
        $1 >= debut - 604800 { ancien[$2] = $0 }
        END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
    printf '%s\n' "${releves[@]}"
} | sort -s -t "$SEP" -k1,1n > "$provisoire"
mv -f "$provisoire" "$fichier_etat"

texte="${suivies} interface(s) active(s), ${total_erreurs} erreur(s) et ${total_rejets} rejet(s) en ${fenetre} min"
(( nouvelles == suivies )) && texte="${suivies} interface(s) active(s), premier relevé"
conclure "$texte"
