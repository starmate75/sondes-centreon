#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_nfs_serveur.sh
# Description : Supervise un serveur NFS côté serveur : exports réellement
#               publiés, fils d'exécution saturés, erreurs et clients connectés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_nfs_serveur.sh [-x <valeur>] [-f <n>] [-w <n>] [-R]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le montage client est couvert par check_nfs.sh. Ici, c'est le serveur : un
# export ajouté à /etc/exports sans exportfs -ra n'existe pas, et huit fils
# d'exécution, valeur d'origine, ne suffisent pas à trente clients.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - aucun fil d'exécution (service arrêté) → CRITICAL
#   - chemin déclaré mais non exporté, ou répertoire disparu → CRITICAL
#   - requêtes arrivées sans fil libre ≥ -w % (défaut 10) → WARNING : augmenter
#     threads= dans /etc/nfs.conf
#   - export en écriture à tous avec no_root_squash → WARNING, sauf avec -R
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux exports essentiels :
#   ./check_nfs_serveur.sh -x /srv/commun,/srv/iso
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_nfs_serveur]=/usr/bin/sudo /usr/lib/nagios/plugins/check_nfs_serveur.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

exiges=""
fenetre=15
seuil_warning=10
racine_ok=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -x  Chemins qui doivent être exportés, séparés par des virgules (défaut :
      ceux de /etc/exports)
  -f  Période de comptage, en minutes (défaut 15)
  -w  Requêtes en attente d'un fil d'exécution, en %, avant WARNING (défaut 10)
  -R  Ne pas signaler les exports no_root_squash ouverts à tous
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "x:f:w:Rt:h" opt; do
    case $opt in
        x) exiges="$OPTARG" ;;
        f) fenetre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        R) racine_ok=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in fenetre seuil_warning delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in exportfs timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Serveur NFS"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT
maintenant=$(date +%s)
releves=()
fichier_etat="/var/tmp/check_nfs_serveur_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "local").etat"
premier_releve=""
[[ -s "$fichier_etat" ]] || premier_releve="premier relevé, hausses connues au prochain passage"

# Hausse d'un compteur sur les « fenetre » dernières minutes, rangée dans « hausse ».
# Comparer au seul passage précédent ferait retomber l'alerte dès le contrôle
# suivant, avant même qu'elle soit confirmée. Un compteur remis à zéro par un
# redémarrage repart de sa nouvelle valeur ; un compteur qui n'existait pas au
# passage précédent compte en entier
hausse_de() {
    hausse=$(awk -F"$SEP" -v cle="$1" -v valeur="$2" -v debut=$((maintenant - fenetre * 60)) '
        $2 == cle {
            if (vu && $1 >= debut) total += ($3 >= precedent) ? $3 - precedent : $3
            precedent = $3; vu = 1
        }
        END {
            if (vu) total += (valeur >= precedent) ? valeur - precedent : valeur
            else if (NR > 0) total = valeur
            printf "%.0f", total
        }' "$fichier_etat" 2>/dev/null)
    hausse=${hausse:-0}
    releves+=("${maintenant}${SEP}$1${SEP}$2")
}

# Conserve les relevés de la fenêtre, plus le dernier qui la précède
enregistrer() {
    local provisoire
    provisoire=$(mktemp "${fichier_etat}.XXXXXX" 2>/dev/null) || { echo "UNKNOWN - ${prefixe} : écriture impossible dans $(dirname "$fichier_etat")"; exit $UNKNOWN; }
    {
        awk -F"$SEP" -v debut=$((maintenant - fenetre * 60)) '
            $1 >= debut { if ($2 in ancien) { print ancien[$2]; delete ancien[$2] } print; next }
            $1 >= debut - 604800 { ancien[$2] = $0 }
            END { for (c in ancien) print ancien[c] }' "$fichier_etat" 2>/dev/null
        (( ${#releves[@]} > 0 )) && printf '%s\n' "${releves[@]}"
    } | sort -t "$SEP" -k1,1n > "$provisoire"
    mv -f "$provisoire" "$fichier_etat"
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
    local texte="$1${premier_releve:+ (${premier_releve})}" total=${#problemes[@]}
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
fils=$(cat /proc/fs/nfsd/threads 2>/dev/null)
(( ${fils:-0} > 0 )) || { signaler $CRITICAL "aucun fil d'exécution nfsd : service arrêté"; conclure ""; }
executer actifs exportfs -s
publies=$(awk '{ print $1 }' <<< "$actifs" | sort -u)
if [[ -n "$exiges" ]]; then attendus=$(tr ',' '\n' <<< "$exiges")
else attendus=$(cat /etc/exports /etc/exports.d/*.exports 2>/dev/null | sed 's/#.*//' | awk 'NF > 0 && $1 ~ /^"?\// { gsub(/"/, "", $1); print $1 }' | sort -u); fi
while read -r chemin; do
    [[ -z "$chemin" ]] && continue
    grep -qxF -- "$chemin" <<< "$publies" || { signaler $CRITICAL "${chemin} déclaré mais non exporté (exportfs -ra)"; continue; }
    [[ -d "$chemin" ]] || signaler $CRITICAL "${chemin} exporté mais le répertoire n'existe plus"
done <<< "$attendus"
if (( racine_ok == 0 )); then
    ouverts=$(grep -E '[[:space:]]\*\(' <<< "$actifs" | grep -E '[(,]rw[,)]' | grep 'no_root_squash' | awk '{ print $1 }' | paste -sd, | sed 's/,/, /g')
    [[ -n "$ouverts" ]] && signaler $WARNING "écriture en root ouverte à toutes les machines : ${ouverts}"
fi
# pool_stats : paquets arrivés, sockets mises en attente faute de fil libre
read -r paquets attentes < <(awk '!/^#/ { p += $2; a += $3 } END { print p + 0, a + 0 }' /proc/fs/nfsd/pool_stats 2>/dev/null)
mauvais=$(awk '$1 == "rpc" { print $3 + 0 }' /proc/net/rpc/nfsd 2>/dev/null)
hausse_de paquets "${paquets:-0}"; paquets_h=$hausse
hausse_de attentes "${attentes:-0}"; attentes_h=$hausse
hausse_de mauvais "${mauvais:-0}"; mauvais_h=$hausse
enregistrer
part=$(( paquets_h > 0 ? attentes_h * 100 / paquets_h : 0 ))
(( paquets_h >= 1000 )) && comparer "$part" "$seuil_warning" "" "${part} % des requêtes ont attendu un fil libre (${fils} fils)"
(( mauvais_h > 100 )) && signaler $WARNING "${mauvais_h} requête(s) refusée(s) en ${fenetre} min"
clients=$(find /proc/fs/nfsd/clients -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
mesure exports "$(grep -c . <<< "$publies")"
mesure fils "$fils"
mesure clients_v4 "$clients"
mesure requetes "$paquets_h"
mesure requetes_en_attente "$part" "%" "$seuil_warning"
mesure requetes_refusees "$mauvais_h" "" 100
conclure "$(grep -c . <<< "$publies") export(s) actif(s), ${fils} fils, ${clients} client(s) NFSv4, ${part} % d'attente"
