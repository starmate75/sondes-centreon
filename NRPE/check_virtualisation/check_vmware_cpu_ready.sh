#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vmware_cpu_ready.sh
# Description : Mesure ce que la surcharge des hôtes VMware coûte aux machines
#               virtuelles : attente d'un processeur (CPU Ready), co-stop,
#               mémoire reprise ou paginée
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ./check_vmware_cpu_ready.sh <ip> [-p <n>] [-k] [-w <n>]
#               [-c <n>] [-s <n>] [-m <n>] [-n <n>] [-E <valeur>] [-C <valeur>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une machine peut ramer avec un processeur à 30 % : elle est prête à
# travailler et attend que l'hôte lui en donne un. Rien ne le montre de
# l'intérieur.
#
# Le co-stop frappe les machines à trop nombreux processeurs virtuels : tous
# doivent avancer ensemble.
#
# Le client govc de VMware doit être installé ; un rôle « Lecture seule » suffit.
#
# Contrôles :
#   - CPU Ready moyen de chaque machine allumée, par processeur virtuel
#   - Co-stop moyen, par processeur virtuel
#   - Mémoire reprise par le ballon ou paginée par l'hôte : l'hôte manque de
#     mémoire
#
# Fichier d'identifiants (-C, défaut /etc/centreon/vmware_credentials.conf) :
#   VMWARE_UTILISATEUR="supervision@vsphere.local"
#   VMWARE_MOT_DE_PASSE="xxxxxxxxxxxx"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_vmware_cpu_ready.sh 192.0.2.10
#
#   Hors machines de test, sur 15 minutes :
#   ./check_vmware_cpu_ready.sh 192.0.2.10 -k -E '^test-' -n 45
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_vmware_cpu_ready.sh $HOSTADDRESS$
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
ready_warn=5
ready_crit=10
costop_warn=3
memoire_warn=1
releves=15
exclusion=""
fichier_creds="/etc/centreon/vmware_credentials.conf"
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du vCenter, ou d'un hôte ESXi seul (premier argument)
  -p  Port (défaut 443)
  -k  Accepter un certificat non reconnu
  -w  CPU Ready par processeur virtuel en %, WARNING (défaut 5)
  -c  CPU Ready par processeur virtuel en %, CRITICAL (défaut 10)
  -s  Co-stop par processeur virtuel en %, WARNING (défaut 3)
  -m  Mémoire reprise par le ballon ou paginée par l'hôte en Mo, WARNING
      (défaut 1 ; vide : ne pas contrôler)
  -n  Relevés de 20 secondes à moyenner (défaut 15, soit 5 minutes)
  -E  Expression régulière des machines à ignorer
  -C  Fichier d'identifiants (défaut /etc/centreon/vmware_credentials.conf)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:kw:c:s:m:n:E:C:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        k) insecure=1 ;;
        w) ready_warn="$OPTARG" ;;
        c) ready_crit="$OPTARG" ;;
        s) costop_warn="$OPTARG" ;;
        m) memoire_warn="$OPTARG" ;;
        n) releves="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port ready_warn ready_crit costop_warn memoire_warn releves; do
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

prefixe="CPU Ready ${hote}"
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

collecter machines m name runtime.powerState summary.config.numCpu summary.config.template summary.quickStats
actives=$(jq -c 'select(."runtime.powerState" == "poweredOn" and ."summary.config.template" != true)' <<< "$machines") || lecture_ratee
[[ -n "$exclusion" ]] && actives=$(jq -c --arg e "$exclusion" 'select(.name | test($e) | not)' <<< "$actives")
suivies=$(grep -c . <<< "$actives")
(( suivies == 0 )) && { signaler $UNKNOWN "aucune machine allumée visible avec ce compte"; conclure ""; }

# Cent machines par requête : au-delà, vCenter refuse la question
mapfile -t references < <(jq -r '"VirtualMachine:" + .id' <<< "$actives")
: > "${dossier}/mesures"
for (( i = 0; i < ${#references[@]}; i += 100 )); do
    lire_govc reponse metric.sample -json -i 20 -n "${releves%.*}" "${references[@]:i:100}" cpu.ready.summation cpu.costop.summation
    printf '%s\n' "$reponse" >> "${dossier}/mesures"
done
pire=0; pire_nom=""; mesurees=0
while IFS="$SEP" read -r nom ready costop ballon pagine; do
    [[ -z "$nom" ]] && continue
    if [[ -n "$ready" ]]; then
        mesurees=$((mesurees + 1))
        comparer "$ready" "$ready_warn" "$ready_crit" "${nom} : attend un processeur ${ready} % du temps"
        if (( $(awk -v a="$ready" -v b="$pire" 'BEGIN { print (a > b) }') )); then pire=$ready; pire_nom=$nom; fi
    fi
    [[ -n "$costop" ]] && comparer "$costop" "$costop_warn" "" "${nom} : co-stop de ${costop} %"
    [[ -z "$memoire_warn" ]] && continue
    (( ballon >= ${memoire_warn%.*} && ballon > 0 )) && signaler $WARNING "${nom} : ${ballon} Mo repris par le ballon"
    (( pagine >= ${memoire_warn%.*} && pagine > 0 )) && signaler $WARNING "${nom} : ${pagine} Mo paginés par l'hôte"
done < <(jq -r --slurpfile m "${dossier}/mesures" '
    # L instance vide porte le total de la machine
    ([$m[].sample[]? | .entity.value as $v | (.sampleInfo[0].interval // 20) as $i | .value[]? | select((.instance // "") == "" or .instance == "*") | select((.value | length) > 0)
        | {key: ($v + "/" + .name), value: ((.value | add / length) / ($i * 10))}] | from_entries) as $r
    | (."summary.config.numCpu" // 1) as $n | ."summary.quickStats" as $q
    | [.name, ($r[.id + "/cpu.ready.summation"] | if . == null then "" else (. / $n * 100 | round / 100 | tostring) end), ($r[.id + "/cpu.costop.summation"] | if . == null then "" else (. / $n * 100 | round / 100 | tostring) end), ($q.balloonedMemory // 0 | tostring), ($q.swappedMemory // 0 | tostring)] | join("\u001f")' <<< "$actives")
wait $! || lecture_ratee
(( mesurees == 0 )) && signaler $UNKNOWN "aucune mesure de processeur rendue par vSphere"
mesure cpu_ready_maximal "$pire" % "$ready_warn" "$ready_crit"
mesure machines "$suivies"
conclure "${suivies} machine(s) allumée(s), CPU Ready au plus à ${pire} %${pire_nom:+ (${pire_nom})}"
