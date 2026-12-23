#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_esxi.sh
# Description : Surveille les hôtes ESXi : connexion, capteurs matériels,
#               processeur, mémoire et redémarrage récent
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_vmware_esxi.sh <ip> [-p <n>] [-k] [-u <n>] [-U <n>]
#               [-m <n>] [-M <n>] [-r <n>] [-E <valeur>] [-s <valeur>]
#               [-C <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un hôte qui redémarre seul après un écran violet revient sans rien dire :
# haute disponibilité et DRS ont tout déplacé avant qu'on regarde.
#
# Le client govc de VMware doit être installé ; un rôle « Lecture seule » suffit.
#
# Contrôles :
#   - Hôte déconnecté ou qui ne répond plus → CRITICAL ; en maintenance → rien
#   - Capteur matériel en alerte (jaune) → WARNING, en défaut (rouge) →
#     CRITICAL
#   - Processeur et mémoire de chaque hôte
#   - Hôte redémarré récemment → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/vmware_credentials.conf) :
#   VMWARE_UTILISATEUR="supervision@vsphere.local"
#   VMWARE_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_vmware_esxi.sh 192.0.2.10
#
#   Capteur de batterie connu pour mentir :
#   ./check_vmware_esxi.sh 192.0.2.10 -k -s 'Battery'
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vmware_esxi.sh $HOSTADDRESS$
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
cpu_warn=85
cpu_crit=95
mem_warn=88
mem_crit=95
redemarrage=60
exclusion=""
capteurs_ignores=""
fichier_creds="/etc/centreon/vmware_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du vCenter, ou d'un hôte ESXi seul (premier argument)
  -p  Port (défaut 443)
  -k  Accepter un certificat non reconnu
  -u  Processeur de l'hôte en %, WARNING (défaut 85)
  -U  Processeur de l'hôte en %, CRITICAL (défaut 95)
  -m  Mémoire de l'hôte en %, WARNING (défaut 88)
  -M  Mémoire de l'hôte en %, CRITICAL (défaut 95)
  -r  Minutes sous lesquelles un redémarrage est signalé (défaut 60)
  -E  Expression régulière des hôtes à ignorer
  -s  Expression régulière des capteurs à ignorer, « hôte/capteur »
  -C  Fichier d'identifiants (défaut /etc/centreon/vmware_credentials.conf)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:ku:U:m:M:r:E:s:C:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        k) insecure=1 ;;
        u) cpu_warn="$OPTARG" ;;
        U) cpu_crit="$OPTARG" ;;
        m) mem_warn="$OPTARG" ;;
        M) mem_crit="$OPTARG" ;;
        r) redemarrage="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        s) capteurs_ignores="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port cpu_warn cpu_crit mem_warn mem_crit redemarrage; do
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

prefixe="ESXi ${hote}"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

collecter hotes h name runtime.connectionState runtime.inMaintenanceMode summary.quickStats summary.hardware runtime.healthSystemRuntime.systemHealthInfo.numericSensorInfo runtime.healthSystemRuntime.hardwareStatusInfo
suivis=0; maintenance=0
while IFS="$SEP" read -r nom liaison entretien cpu memoire marche; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    suivis=$((suivis + 1))
    [[ "$entretien" == "true" ]] && { maintenance=$((maintenance + 1)); continue; }
    case $liaison in
        connected) ;;
        disconnected) signaler $CRITICAL "${nom} déconnecté du vCenter"; continue ;;
        *) signaler $CRITICAL "${nom} ne répond plus"; continue ;;
    esac
    if [[ -n "$cpu" ]]; then
        comparer "$cpu" "$cpu_warn" "$cpu_crit" "${nom} : processeur à ${cpu} %"
        mesure "processeur_${nom}" "$cpu" % "$cpu_warn" "$cpu_crit"
    fi
    if [[ -n "$memoire" ]]; then
        comparer "$memoire" "$mem_warn" "$mem_crit" "${nom} : mémoire à ${memoire} %"
        mesure "memoire_${nom}" "$memoire" % "$mem_warn" "$mem_crit"
    fi
    if [[ -n "$marche" && -n "$redemarrage" ]] && (( marche < ${redemarrage%.*} * 60 )); then signaler $WARNING "${nom} redémarré il y a $(duree "$marche")"; fi
done < <(jq -r 'def part(a; b): if (b // 0) > 0 and a != null then (a * 1000 / b | round / 10 | tostring) else "" end;
    ."summary.quickStats" as $q | ."summary.hardware" as $m
    | [.name, ."runtime.connectionState", (."runtime.inMaintenanceMode" | tostring), part($q.overallCpuUsage; ($m.cpuMhz // 0) * ($m.numCpuCores // 0)), part($q.overallMemoryUsage; ($m.memorySize // 0) / 1048576), ($q.uptime // "" | tostring)] | join("\u001f")' <<< "$hotes")
wait $! || lecture_ratee
(( suivis == 0 )) && { signaler $UNKNOWN "aucun hôte visible avec ce compte"; conclure ""; }

while IFS="$SEP" read -r nom capteur couleur; do
    [[ -z "$nom" ]] && continue
    [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
    [[ -n "$capteurs_ignores" && "${nom}/${capteur}" =~ $capteurs_ignores ]] && continue
    gravite=$WARNING
    [[ "$couleur" == "red" ]] && gravite=$CRITICAL
    signaler "$gravite" "${nom} : ${capteur} en $( ((gravite == CRITICAL)) && echo "défaut" || echo "alerte")"
done < <(jq -r '.name as $n | select(."runtime.connectionState" == "connected" and ."runtime.inMaintenanceMode" != true)
    | [(."runtime.healthSystemRuntime.systemHealthInfo.numericSensorInfo" // [])[] | {n: .name, c: (.healthState.key // "" | ascii_downcase)}] as $a
    | (."runtime.healthSystemRuntime.hardwareStatusInfo" // {}) as $m
    | [(($m.cpuStatusInfo // []) + ($m.memoryStatusInfo // []) + ($m.storageStatusInfo // []))[] | {n: .name, c: (.status.key // "" | ascii_downcase)}] as $b
    # Le bilan général ne fait que répéter le capteur fautif
    | [$a[], $b[] | select((.c == "yellow" or .c == "red") and (.n | test("Rollup Health State") | not))] | unique[] | [$n, .n, .c] | join("\u001f")' <<< "$hotes")
wait $! || lecture_ratee
mesure hotes "$suivis"
mesure en_maintenance "$maintenance"
conclure "${suivis} hôte(s) en état$( ((maintenance > 0)) && echo ", dont ${maintenance} en maintenance")"
