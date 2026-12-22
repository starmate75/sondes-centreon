#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_proxmox_capacite.sh
# Description : Vérifie qu'une grappe Proxmox VE supporterait la perte de son
#               plus gros nœud, et mesure la surallocation du processeur et de
#               la mémoire
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_proxmox_capacite.sh <ip> [-p <n>] [-H] [-k] [-r <n>]
#               [-x <n>] [-m <n>] [-C <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une grappe de trois nœuds remplis à 80 % a la haute disponibilité activée, et
# pas la place de redémarrer les machines d'un seul nœud. Le calcul se fait sur
# la mémoire attribuée aux machines en marche : c'est elle qu'il faudra trouver
# ailleurs.
#
# Contrôles :
#   - mémoire attribuée aux machines en marche > mémoire des nœuds restants,
#     une fois les -r plus gros perdus (défaut 1) → CRITICAL
#   - mémoire attribuée sur un nœud ≥ -m % de sa mémoire (défaut 100) → WARNING
#   - processeurs virtuels ≥ -x par cœur (défaut 4) → WARNING
#
# Fichier d'identifiants (-C, défaut /etc/centreon/pve_credentials.conf) :
# Jeton d'API avec le rôle PVEAuditor sur /, donné au compte et au jeton :
#   PVE_JETON="sonde@pve!centreon=<secret>"
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Test à la main :
#   ./check_proxmox_capacite.sh 192.0.2.10
#
#   Grappe d'essai, sans marge exigée :
#   ./check_proxmox_capacite.sh 192.0.2.10 -r 0 -x 8 -m 150
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_proxmox_capacite.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'
# Centreon coupe une sonde à 60 s : tout doit être lu avant
readonly BUDGET=50

hote=""
port=8006
https=1
insecure=0
reserve=1
ratio_cpu=4
ratio_memoire=100
fichier_creds="/etc/centreon/pve_credentials.conf"
delai=10
creds_explicite=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur Capacité Proxmox (premier argument)
  -p  Port (défaut 8006)
  -H  HTTP simple au lieu de HTTPS
  -k  Ne pas vérifier le certificat
  -r  Nœuds dont la perte doit être supportée (défaut 1 ; 0 = ne pas contrôler)
  -x  Processeurs virtuels par cœur avant WARNING (défaut 4)
  -m  Mémoire attribuée avant WARNING, en % de la mémoire physique (défaut 100)
  -C  Fichier d'identifiants (défaut /etc/centreon/pve_credentials.conf)
  -t  Délai maximum par requête en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Hkr:x:m:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        H) https=0 ;;
        k) insecure=1 ;;
        r) reserve="$OPTARG" ;;
        x) ratio_cpu="$OPTARG" ;;
        m) ratio_memoire="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for nombre in port reserve ratio_cpu ratio_memoire delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in curl jq; do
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
[[ -n "${PVE_JETON:-}" ]] || { echo "UNKNOWN - PVE_JETON absent de ${fichier_creds}"; exit $UNKNOWN; }

schema="http"
(( https == 1 )) && schema="https"
base_url="${schema}://${hote}:${port}"
prefixe="Capacité Proxmox ${hote}"
options_curl=()
(( insecure == 1 )) && options_curl+=(-k)
config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$config_curl"' EXIT
options_curl+=(--config "$config_curl")
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Ajoute un en-tête HTTP à la configuration curl : le secret n'apparaît jamais
# dans la liste des processus
entete_curl() {
    local texte=${1//\\/\\\\}
    printf 'header = "%s"\n' "${texte//\"/\\\"}" >> "$config_curl"
}

# Interroge une route et range le corps dans la variable nommée $2 ; code HTTP
# dans code_http. Appelée hors sous-shell pour que ses exit terminent la sonde.
# $3 : codes HTTP tolérés en plus de 200 ; ensuite : arguments curl
appel() {
    local contenu_appel retour_appel reste_appel=$((BUDGET - SECONDS))
    (( reste_appel < 1 )) && { echo "UNKNOWN - ${prefixe} : ${BUDGET} s écoulées avant la fin des lectures"; exit $UNKNOWN; }
    (( reste_appel > delai )) && reste_appel=$delai
    contenu_appel=$(curl -s -S --max-time "$reste_appel" "${options_curl[@]}" -w '\n%{http_code}' "${@:4}" "${base_url}$1" 2>&1)
    retour_appel=$?
    if (( retour_appel != 0 )); then
        echo "CRITICAL - ${prefixe} : injoignable ($(grep -m1 '^curl: (' <<< "$contenu_appel" | sed 's/^curl: ([0-9]*) //' | tr '|' '/' | cut -c1-140))"
        exit $CRITICAL
    fi
    code_http=${contenu_appel##*$'\n'}
    contenu_appel=${contenu_appel%$'\n'*}
    if [[ "$code_http" == "200" || " ${3:-} " == *" ${code_http} "* ]]; then
        printf -v "$2" '%s' "$contenu_appel"
        return 0
    fi
    contenu_appel=$(head -c 150 <<< "$contenu_appel" | tr '\n|' ' /')
    case $code_http in
        401|403) echo "UNKNOWN - ${prefixe} : accès refusé (HTTP ${code_http} sur ${1%%\?*}), identifiants à vérifier"; exit $UNKNOWN ;;
        3??|404) echo "UNKNOWN - ${prefixe} : HTTP ${code_http} sur ${1%%\?*}, port, chemin ou version à vérifier"; exit $UNKNOWN ;;
        *) echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur ${1%%\?*} (${contenu_appel})"; exit $CRITICAL ;;
    esac
}

# Comme appel, mais exige une réponse JSON
appel_json() {
    appel "$@"
    jq -e 'type' <<< "${!2}" >/dev/null 2>&1 && return 0
    echo "UNKNOWN - ${prefixe} : réponse illisible sur ${1%%\?*} (JSON attendu)"
    exit $UNKNOWN
}

# Sans droits, Proxmox VE donne la liste des nœuds sans leurs mesures, et des
# réponses vides partout ailleurs : la sonde serait faussement verte
exiger_droits_pve() {
    jq -e '[.data[]? | select(.type == "node")] | length > 0 and any(.[]; has("maxmem"))' <<< "$1" >/dev/null 2>&1 && return
    echo "UNKNOWN - ${prefixe} : droits insuffisants, rôle PVEAuditor à donner sur / au compte et au jeton"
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
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

entete_curl "Authorization: PVEAPIToken=${PVE_JETON}"

appel_json '/api2/json/cluster/resources' ressources
exiger_droits_pve "$ressources"
bilan=$(jq -r --argjson r "${reserve%.*}" '.data as $d | [$d[] | select(.type == "node" and .status == "online")] as $n | [$d[] | select((.type == "qemu" or .type == "lxc") and .status == "running")] as $m
    | ([$n[].maxmem] | sort) as $t | [($n | length), ([$m[].maxmem] | add // 0), ($t | add // 0), ($t[:([($t | length) - $r, 0] | max)] | add // 0), ($m | length)] | map(tostring) | join("\u001f")' <<< "$ressources") || lecture_ratee
IFS="$SEP" read -r nb attribuee physique restante machines <<< "$bilan"
(( nb > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun nœud visible, rôle PVEAuditor à donner au compte et au jeton"; exit $UNKNOWN; }
if (( ${reserve%.*} > 0 )); then
    if (( nb <= ${reserve%.*} )); then signaler $WARNING "${nb} nœud(s) en ligne : la perte de ${reserve} ne laisserait rien"
    elif (( attribuee > restante )); then signaler $CRITICAL "perte de ${reserve} nœud(s) non supportée : $(octets "$attribuee") attribués pour $(octets "$restante") restants"; fi
fi
pire_cpu=0
while IFS="$SEP" read -r noeud coeurs memoire vcpu promis; do
    [[ -z "$noeud" ]] && continue
    ratio=$(LC_ALL=C awk -v v="$vcpu" -v c="$coeurs" 'BEGIN { printf "%.2f", c ? v / c : 0 }'); part=$(( memoire > 0 ? promis * 100 / memoire : 0 ))
    LC_ALL=C awk -v a="$ratio" -v b="$pire_cpu" 'BEGIN { exit !(a > b) }' && pire_cpu=$ratio
    comparer "$ratio" "$ratio_cpu" "" "${noeud} : ${vcpu} processeurs virtuels pour ${coeurs} cœurs"
    comparer "$part" "$ratio_memoire" "" "${noeud} : $(octets "$promis") attribués, ${part} % de sa mémoire"
done < <(jq -r '.data as $d | $d[] | select(.type == "node" and .status == "online") | .node as $n | [$d[] | select((.type == "qemu" or .type == "lxc") and .status == "running" and .node == $n)] as $m | [$n, .maxcpu, .maxmem, ([$m[].maxcpu] | add // 0), ([$m[].maxmem] | add // 0)] | map(tostring) | join("\u001f")' <<< "$ressources")
wait $! || lecture_ratee
mesure memoire_attribuee "$attribuee" "B"
mesure memoire_physique "$physique" "B"
mesure memoire_sans_le_plus_gros "$restante" "B"
mesure vcpu_par_coeur "$pire_cpu" "" "$ratio_cpu"
conclure "${machines} machine(s) en marche, $(octets "$attribuee") attribués sur $(octets "$physique")$( (( ${reserve%.*} > 0 )) && echo ", perte de ${reserve} nœud(s) supportée")"
