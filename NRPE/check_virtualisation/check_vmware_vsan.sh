#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_vsan.sh
# Description : Surveille le stockage vSAN d'une grappe VMware : partition du
#               réseau, disques en défaut et remplissage
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_vmware_vsan.sh <ip> [-p <n>] [-k] [-w <n>] [-c <n>]
#               [-E <valeur>] [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Au-delà de 80 %, vSAN déplace ses données pour rééquilibrer les disques et
# les performances s'effondrent. Il faut aussi garder de quoi reconstruire un
# hôte perdu.
#
# Le client govc de VMware doit être installé ; un rôle « Lecture seule » suffit.
#
# Contrôles :
#   - Hôte qui ne voit pas tous les membres de sa grappe : réseau vSAN coupé en
#     deux → CRITICAL
#   - Disque en défaut, vu par l'hôte → CRITICAL
#   - Banque de données vSAN inaccessible → CRITICAL, et son remplissage
#   - Aucune grappe vSAN → UNKNOWN
#
# Fichier d'identifiants (-C, défaut /etc/centreon/vmware_credentials.conf) :
#   VMWARE_UTILISATEUR="supervision@vsphere.local"
#   VMWARE_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_vmware_vsan.sh 192.0.2.10
#
#   Grappe d'essai ignorée :
#   ./check_vmware_vsan.sh 192.0.2.10 -k -E 'labo'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vmware_vsan.sh $HOSTADDRESS$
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
disque_warn=70
disque_crit=80
exclusion=""
fichier_creds="/etc/centreon/vmware_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du vCenter, ou d'un hôte ESXi seul (premier argument)
  -p  Port (défaut 443)
  -k  Accepter un certificat non reconnu
  -w  Remplissage de la banque vSAN en %, WARNING (défaut 70)
  -c  Remplissage de la banque vSAN en %, CRITICAL (défaut 80)
  -E  Expression régulière des grappes et hôtes à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/vmware_credentials.conf)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:kw:c:E:C:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        k) insecure=1 ;;
        w) disque_warn="$OPTARG" ;;
        c) disque_crit="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port disque_warn disque_crit; do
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

prefixe="vSAN ${hote}"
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

collecter hotes h name parent runtime.connectionState runtime.inMaintenanceMode config.vsanHostConfig runtime.vsanRuntimeInfo
collecter banques s summary
membres=0
while IFS="$SEP" read -r nom voisins total defauts; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    membres=$((membres + 1))
    (( voisins < total )) && signaler $CRITICAL "${nom} ne voit que ${voisins} membre(s) vSAN sur ${total}"
    [[ -n "$defauts" ]] && signaler $CRITICAL "${nom} : disque vSAN en défaut (${defauts:0:140})"
done < <(jq -rs '[.[] | select(."config.vsanHostConfig".enabled == true and ."runtime.connectionState" == "connected")] | group_by(."config.vsanHostConfig".clusterInfo.uuid)[]
    | (map(select(."runtime.inMaintenanceMode" != true)) | length) as $t | .[] | select(."runtime.inMaintenanceMode" != true) | ."runtime.vsanRuntimeInfo" as $v
    | [.name, ($v.membershipList // [] | length), $t, ([$v.diskIssues[]? | .diskId + " " + .issue] | join(", "))] | map(tostring) | join("\u001f")' <<< "$hotes")
wait $! || lecture_ratee
nb_banques=0
while IFS="$SEP" read -r nom accessible part; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    nb_banques=$((nb_banques + 1))
    if [[ "$accessible" != "true" ]]; then signaler $CRITICAL "banque ${nom} inaccessible"; continue; fi
    comparer "$part" "$disque_warn" "$disque_crit" "banque ${nom} remplie à ${part} %"
    mesure "remplissage_${nom}" "$part" % "$disque_warn" "$disque_crit"
done < <(jq -r '.summary | select(.type == "vsan") | [.name, (.accessible | tostring), (if (.capacity // 0) > 0 then ((.capacity - .freeSpace) * 1000 / .capacity | round / 10 | tostring) else "0" end)] | join("\u001f")' <<< "$banques")
wait $! || lecture_ratee
(( membres + nb_banques == 0 )) && signaler $UNKNOWN "aucune grappe vSAN visible avec ce compte"
mesure hotes "$membres"
conclure "${membres} hôte(s) vSAN qui se voient tous, ${nb_banques} banque(s) de données"
