#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_liens_reseau.sh
# Description : Vérifie que chaque commutateur virtuel des hôtes ESXi garde ses
#               liens physiques et leur redondance
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_vmware_liens_reseau.sh <ip> [-p <n>] [-k] [-s <n>] [-r]
#               [-E <valeur>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un câble débranché ne coupe rien tant que l'autre tient. Une carte de 10
# Gbit/s négociée à 100 Mbit/s non plus : tout marche, au ralenti.
#
# Le client govc de VMware doit être installé ; un rôle « Lecture seule » suffit.
#
# Contrôles :
#   - Commutateur virtuel sans aucun lien physique actif → CRITICAL
#   - Lien coupé alors qu'un autre tient → WARNING
#   - Débit sous le minimum, ou lien en semi-duplex → WARNING
#   - Cartes rattachées à aucun commutateur → ignorées
#
# Fichier d'identifiants (-C, défaut /etc/centreon/vmware_credentials.conf) :
#   VMWARE_UTILISATEUR="supervision@vsphere.local"
#   VMWARE_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_vmware_liens_reseau.sh 192.0.2.10
#
#   Redondance exigée partout :
#   ./check_vmware_liens_reseau.sh 192.0.2.10 -k -r -s 10000
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vmware_liens_reseau.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=443
insecure=0
debit=1000
redondance=0
exclusion=""
fichier_creds="/etc/centreon/vmware_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du vCenter, ou d'un hôte ESXi seul (premier argument)
  -p  Port (défaut 443)
  -k  Accepter un certificat non reconnu
  -s  Débit minimal d'un lien en Mbit/s, WARNING en dessous (défaut 1000)
  -r  Signaler aussi les commutateurs reliés par un seul lien
  -E  Expression régulière à ignorer, « hôte/commutateur » ou « hôte/carte »
  -C  Fichier d'identifiants (défaut /etc/centreon/vmware_credentials.conf)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:ks:rE:C:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        k) insecure=1 ;;
        s) debit="$OPTARG" ;;
        r) redondance=1 ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port debit; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in govc jq timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi
for variable in VMWARE_UTILISATEUR VMWARE_MOT_DE_PASSE; do
    [[ -n "${!variable:-}" ]] || { echo "UNKNOWN - ${variable} absent de ${fichier_creds}"; exit $UNKNOWN; }
done

prefixe="Liens ESXi ${hote}"
# govc lit le compte dans l'environnement, jamais en argument
adresse=$hote
[[ "$hote" == *:* ]] && adresse="[${hote}]"
export GOVC_URL="https://${adresse}:${port}/sdk" GOVC_USERNAME="$VMWARE_UTILISATEUR" GOVC_PASSWORD="$VMWARE_MOT_DE_PASSE" GOVC_INSECURE="$insecure" GOVC_PERSIST_SESSION=false
timeout 8 bash -c ": < /dev/tcp/${hote}/${port}" 2>/dev/null || { echo "CRITICAL - ${prefixe} : injoignable sur le port ${port}"; exit $CRITICAL; }
dossier=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$dossier"' EXIT
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Lance govc et range sa réponse JSON dans la variable nommée $1
lire_govc() {
    local sortie_govc retour_govc motif_govc reste_govc=$((BUDGET - SECONDS))
    (( reste_govc < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    sortie_govc=$(timeout "$reste_govc" govc "${@:2}" 2>"${dossier}/erreurs")
    retour_govc=$?
    if (( retour_govc == 0 )); then
        printf -v "$1" '%s' "$sortie_govc"
        return 0
    fi
    motif_govc=$(tr '\n|' ' /' < "${dossier}/erreurs" | sed 's/^[^ ]*govc: //; s/<LocalizedMethodFault.*//; s/  */ /g; s/ *$//' | cut -c1-150)
    case $motif_govc in
        *"connection refused"*|*"no route to host"*|*"i/o timeout"*|*"connection reset"*) echo "CRITICAL - ${prefixe} : injoignable (${motif_govc})"; exit $CRITICAL ;;
        *x509*) echo "UNKNOWN - ${prefixe} : certificat non reconnu, option -k pour l'accepter (${motif_govc##*x509: })" ;;
        *"incorrect user name"*|*InvalidLogin*|*"Login failure"*) echo "UNKNOWN - ${prefixe} : compte ou mot de passe refusé" ;;
        *NoPermission*|*"Permission to perform"*) echo "UNKNOWN - ${prefixe} : droits insuffisants pour ce compte (rôle Lecture seule à la racine)" ;;
        *) if (( retour_govc == 124 )); then motif_govc="pas de réponse en ${reste_govc} s"; fi
           echo "UNKNOWN - ${prefixe} : lecture vSphere en échec (${motif_govc:-code ${retour_govc}})" ;;
    esac
    exit $UNKNOWN
}

# Lit des propriétés de tous les objets d'un type ($2 : h hôtes, m machines, c
# grappes) et range une ligne JSON par objet dans la variable nommée $1. Une
# propriété sans valeur est absente de l'objet
collecter() {
    local brut_collecte objets_collecte
    lire_govc brut_collecte object.collect -json -type "$2" / "${@:3}"
    objets_collecte=$(jq -c '{id: .obj.value} + ([.changeSet[]? | {(.name): (.val | if type == "object" and has("_value") then ._value else . end)}] | add // {})' <<< "$brut_collecte") || lecture_ratee
    printf -v "$1" '%s' "$objets_collecte"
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
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

collecter hotes h name runtime.connectionState config.network.pnic config.network.vswitch config.network.proxySwitch
hotes_lus=0; liens=0; actifs=0; precedent=""
while IFS="$SEP" read -r nom commutateur cartes montees coupees; do
    [[ -z "$nom" ]] && continue
    [[ "$nom" != "$precedent" ]] && { hotes_lus=$((hotes_lus + 1)); precedent=$nom; }
    [[ -n "$exclusion" && "${nom}/${commutateur}" =~ $exclusion ]] && continue
    liens=$((liens + cartes)); actifs=$((actifs + montees))
    if (( montees == 0 )); then signaler $CRITICAL "${nom}/${commutateur} : aucun lien actif (${coupees})"
    elif (( montees < cartes )); then signaler $WARNING "${nom}/${commutateur} : lien coupé (${coupees})"
    elif (( redondance == 1 && cartes == 1 )); then signaler $WARNING "${nom}/${commutateur} : un seul lien, sans redondance"; fi
done < <(jq -r 'select(."runtime.connectionState" == "connected") | .name as $n | ((."config.network.pnic" // []) | map({key: .key, value: .}) | from_entries) as $c
    | ((."config.network.vswitch" // [])[] | {n: .name, p: (.pnic // [])}), ((."config.network.proxySwitch" // [])[] | {n: .dvsName, p: (.pnic // [])})
    | select((.p | length) > 0) | [.p[] | $c[.] // {device: "carte inconnue"}] as $l
    | [$n, .n, ($l | length | tostring), ([$l[] | select(.linkSpeed)] | length | tostring), ([$l[] | select(.linkSpeed | not) | .device] | join(", "))] | join("\u001f")' <<< "$hotes")
wait $! || lecture_ratee
while IFS="$SEP" read -r nom carte vitesse duplex; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "${nom}/${carte}" =~ $exclusion ]] && continue
    [[ -n "$debit" ]] && (( vitesse < ${debit%.*} )) && signaler $WARNING "${nom}/${carte} : lien à ${vitesse} Mbit/s (minimum ${debit})"
    [[ "$duplex" == "false" ]] && signaler $WARNING "${nom}/${carte} : lien en semi-duplex"
done < <(jq -r 'select(."runtime.connectionState" == "connected") | .name as $n | ([((."config.network.vswitch" // [])[], (."config.network.proxySwitch" // [])[]) | .pnic[]?] | unique) as $u
    | (."config.network.pnic" // [])[] | select(.linkSpeed and (.key as $k | $u | index($k))) | [$n, .device, (.linkSpeed.speedMb | tostring), (.linkSpeed.duplex | tostring)] | join("\u001f")' <<< "$hotes")
wait $! || lecture_ratee
(( liens == 0 )) && signaler $UNKNOWN "aucun commutateur virtuel visible avec ce compte"
mesure liens "$liens"
mesure liens_actifs "$actifs"
conclure "${hotes_lus} hôte(s), ${actifs} lien(s) physique(s) actif(s) sur ${liens}"
