#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_drbd.sh
# Description : Supervise la réplication DRBD entre deux serveurs : lien coupé,
#               copie périmée, resynchronisation en cours et divergence
#               (split-brain)
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_drbd.sh [-r <valeur>] [-R <valeur>] [-w <n>] [-t <n>]
#               [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Après une divergence, chaque nœud garde sa version des données et refuse de
# rejoindre l'autre : « StandAlone » des deux côtés, et le service continue sur
# un seul disque. Seule une décision humaine choisit la copie à sacrifier.
#
# DRBD 8.4 (noyau Linux, /proc/drbd) et DRBD 9 (drbdsetup) sont lus.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - disque local en panne, périmé ou inexistant → CRITICAL
#   - lien StandAlone → CRITICAL : divergence probable ; autre lien non établi
#     → CRITICAL
#   - copie distante périmée, resynchronisation → WARNING, avec l'avancement
#   - données pas encore copiées ≥ -w Mo (défaut 100) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Nœud qui doit porter le service :
#   ./check_drbd.sh -r donnees -R Primary
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_drbd]=/usr/bin/sudo /usr/lib/nagios/plugins/check_drbd.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

ressource=""
role=""
seuil_warning=100
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Ressource à surveiller (défaut : toutes)
  -R  Rôle exigé sur ce nœud, Primary ou Secondary (facultatif)
  -w  Données en attente de copie avant WARNING, en Mo (défaut 100)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "r:R:w:t:h" opt; do
    case $opt in
        r) ressource="$OPTARG" ;;
        R) role="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in drbdsetup timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="DRBD"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

# Un jq en échec laisserait une liste vide, donc une sonde au vert
lecture_ratee() {
    echo "UNKNOWN - ${prefixe} : réponse de forme inattendue, analyse impossible"
    exit $UNKNOWN
}

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Lance une commande et range sa sortie dans la variable nommée $1. Un échec
# termine la sonde en UNKNOWN, sauf code retour prévu dans codes_admis
executer() {
    local contenu_lu
    contenu_lu=$(timeout "$delai" "${@:2}" 2>"$journal_erreurs" </dev/null)
    code_retour=$?
    (( code_retour == 124 )) && { echo "UNKNOWN - ${prefixe} : $2 sans réponse en ${delai} s"; exit $UNKNOWN; }
    if [[ ! "$code_retour" =~ ^(${codes_admis:-0})$ ]]; then
        contenu_lu=$(grep -v '^ *$' "$journal_erreurs" | tail -1)
        [[ -z "$contenu_lu" ]] && contenu_lu="code retour ${code_retour}"
        echo "UNKNOWN - ${prefixe} : $2 a échoué ($(tr '|' '/' <<< "$contenu_lu" | cut -c1-160))"
        exit $UNKNOWN
    fi
    printf -v "$1" '%s' "$contenu_lu"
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

exiger_root
ressources=0; attente_max=0
# Verdict commun aux deux versions : nom, rôle, lien, disque local, disque distant, réplication, retard en Ko, avancement
juger() {
    local nom=$1 role_lu=$2 lien=$3 local_d=$4 distant=$5 copie=$6 retard=$(( ${7:-0} / 1024 )) avance=$8
    [[ -n "$ressource" && "$nom" != "$ressource" ]] && return
    ressources=$((ressources + 1)); (( retard > attente_max )) && attente_max=$retard
    [[ -n "$role" && "${role_lu,,}" != "${role,,}" ]] && signaler $CRITICAL "${nom} : rôle ${role_lu} au lieu de ${role}"
    case $local_d in UpToDate) ;; Inconsistent) [[ "$copie" =~ Sync ]] || signaler $CRITICAL "${nom} : copie locale incomplète" ;; *) signaler $CRITICAL "${nom} : disque local ${local_d}" ;; esac
    case $lien in
        Connected) ;;
        StandAlone) signaler $CRITICAL "${nom} : lien abandonné (StandAlone), divergence des données à trancher" ;;
        *) signaler $CRITICAL "${nom} : lien ${lien}, plus de réplication" ;;
    esac
    [[ "$lien" == "Connected" ]] || return
    if [[ "$copie" =~ ^(SyncSource|SyncTarget|PausedSync|VerifyS|VerifyT) ]]; then signaler $WARNING "${nom} : ${copie} en cours${avance:+ (${avance} %)}, encore ${retard} Mo"
    else
        [[ "$distant" == "UpToDate" ]] || signaler $WARNING "${nom} : copie distante ${distant}"
        comparer "$retard" "$seuil_warning" "" "${nom} : ${retard} Mo pas encore copiés"
    fi
}
[[ -r /proc/drbd ]] || { signaler $CRITICAL "module du noyau drbd non chargé, aucune réplication active"; conclure ""; }
if grep -qE '^version: 8' /proc/drbd 2>/dev/null; then
    while IFS="$SEP" read -r numero lien roles disques retard avance; do
        [[ -z "$numero" ]] && continue
        nom=$(timeout "$delai" drbdadm sh-dev all 2>/dev/null | grep -n "/dev/drbd${numero}$" | cut -d: -f1)
        nom=$( [[ -n "$nom" ]] && timeout "$delai" drbdadm sh-resources 2>/dev/null | tr ' ' '\n' | sed -n "${nom}p")
        # DRBD 8 mêle lien et réplication dans un seul état : une synchronisation suppose un lien établi
        copie=$lien; [[ "$lien" =~ (Sync|Verify|^Ahead|^Behind) ]] && lien=Connected
        if [[ "$lien" == "Unconfigured" ]]; then ressources=$((ressources + 1)); signaler $CRITICAL "${nom:-drbd${numero}} : non configuré"; continue; fi
        juger "${nom:-drbd${numero}}" "${roles%%/*}" "$lien" "${disques%%/*}" "${disques##*/}" "$copie" "$retard" "$avance"
    done < <(awk -v sep="$SEP" 'function rendre() { if (n != "") print n sep c sep r sep d sep o sep a } /^ *[0-9]+: cs:/ { rendre(); n = $1; sub(/:/, "", n); c = r = d = o = a = ""; for (i = 2; i <= NF; i++) { if ($i ~ /^cs:/) c = substr($i, 4); if ($i ~ /^ro:/) r = substr($i, 4); if ($i ~ /^ds:/) d = substr($i, 4) } } / oos:/ { match($0, /oos:[0-9]+/); o = substr($0, RSTART + 4, RLENGTH - 4) } /sync.ed:/ { match($0, /[0-9.]+%/); a = substr($0, RSTART, RLENGTH - 1) } END { rendre() }' /proc/drbd)
else
    command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq introuvable"; exit $UNKNOWN; }
    executer rapport drbdsetup status --json --statistics
    while IFS="$SEP" read -r nom role_lu lien local_d distant copie retard avance; do
        [[ -n "$nom" ]] && juger "$nom" "$role_lu" "$lien" "$local_d" "$distant" "$copie" "$retard" "$avance"
    done < <(jq -r '.[] | . as $r | ([.devices[]?["disk-state"]] | map(select(. != "UpToDate")) | first // "UpToDate") as $l
        | (if (.connections | length) == 0 then [{"connection-state": "StandAlone", peer_devices: []}] else .connections end)[]
        | (.peer_devices // []) as $p
        | [$r.name + (if (($r.connections | length) > 1) then "/" + .name else "" end), $r.role, .["connection-state"], $l,
           ([$p[]["peer-disk-state"]] | map(select(. != "UpToDate")) | first // "UpToDate"), ([$p[]["replication-state"]] | map(select(. != "Established")) | first // "Established"),
           ([$p[]["out-of-sync"] // 0] | add // 0), ([$p[]["percent-in-sync"] // empty] | min // "")] | map(tostring) | join("\u001f")' <<< "$rapport")
    wait $! || lecture_ratee
fi
(( ressources == 0 )) && { signaler $CRITICAL "aucune ressource active${ressource:+ nommée ${ressource}}"; conclure ""; }
mesure ressources "$ressources"
mesure donnees_non_copiees "$attente_max" "Mo" "$seuil_warning"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${ressources} réplication(s) à jour des deux côtés"
