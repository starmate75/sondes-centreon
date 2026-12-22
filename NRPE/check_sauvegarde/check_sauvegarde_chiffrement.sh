#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sauvegarde_chiffrement.sh
# Description : Vérifie que les fichiers de sauvegarde sont vraiment chiffrés
#               (GPG, age, OpenSSL, LUKS, 7z, zip), d'après leur contenu et non
#               leur nom
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sauvegarde_chiffrement.sh [-d <valeur>] [-j <n>]
#               [-k <valeur>] [-m <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un gpg en échec dans un tube, et l'archive part en clair chez l'hébergeur,
# avec le nom habituel. Les formats chiffrés portent une signature dans leurs
# premiers octets ; un gzip, un tar ou un export SQL aussi, ce qui permet de
# conclure dans les deux cas. Un disque LUKS se vérifie avec check_luks.sh.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# sauvegardes
#
# Contrôles :
#   - fichier en clair (gzip, zstd, xz, tar, zip, SQL, SQLite…) → CRITICAL,
#     avec son nom
#   - avec -k, fichier chiffré pour une autre clé → CRITICAL
#   - contenu non reconnu → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Exports envoyés hors site :
#   ./check_sauvegarde_chiffrement.sh -d '/srv/hors-site/*' -j 2
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_sauvegarde_chiffrement]=/usr/bin/sudo /usr/lib/nagios/plugins/check_sauvegarde_chiffrement.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

motif=""
jours=7
cle=""
maximum=200

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Sauvegardes, motif accepté entre apostrophes (obligatoire)
  -j  N'examiner que les fichiers de moins de tant de jours (défaut 7 ; 0 =
      tous)
  -k  Identifiant de la clé GPG attendue, 16 derniers caractères (facultatif)
  -m  Fichiers examinés au plus, les plus récents d'abord (défaut 200)
AIDE
}

while getopts "d:j:k:m:h" opt; do
    case $opt in
        d) motif="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        k) cle="$OPTARG" ;;
        m) maximum="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in jours maximum; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Sauvegardes chiffrées"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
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
[[ -n "$motif" ]] || { echo "UNKNOWN - ${prefixe} : préciser les sauvegardes avec -d"; exit $UNKNOWN; }
[[ -z "$cle" ]] || command -v gpg >/dev/null 2>&1 || { echo "UNKNOWN - gpg introuvable"; exit $UNKNOWN; }
liste=$(compgen -G "$motif" | grep -vE '\.(sha256|sha512|md5|sig|log)$' | while IFS= read -r f; do [[ -f "$f" ]] && stat -c '%Y %n' "$f"; done | sort -rn | awk -v l="$(( ${jours%.*} > 0 ? $(date +%s) - ${jours%.*} * 86400 : 0 ))" '$1 >= l { sub(/^[0-9]+ /, ""); print }' | head -n "${maximum%.*}")
[[ -n "$liste" ]] || { signaler $CRITICAL "aucune sauvegarde de moins de ${jours} j (${motif})"; conclure ""; }
total=0; clairs=0; inconnus=0; illisibles=0
while IFS= read -r f; do
    [[ -r "$f" ]] || { illisibles=$((illisibles + 1)); continue; }
    total=$((total + 1)); nom=${f##*/}; tete=$(od -An -v -t x1 -N 32 "$f" | tr -d ' \n'); genre=""
    case $tete in
        1f8b*) genre="gzip en clair" ;; 28b52ffd*) genre="zstd en clair" ;; fd377a585a00*) genre="xz en clair" ;; 425a68*) genre="bzip2 en clair" ;;
        53514c69746520*) genre="base SQLite en clair" ;; 5047444d50*) genre="export PostgreSQL en clair" ;; 2d2d20*) genre="export SQL en clair" ;;
        504b0304*) (( (16#${tete:12:2} & 1) == 1 )) || genre="zip en clair" ;;
        377abcaf271c*) # 7z : le chiffrement AES (06f10701) est annoncé dans l'en-tête, en fin de fichier
            tail -c 4096 "$f" | od -An -v -t x1 | tr -d ' \n' | grep -q '06f10701' || genre="7z en clair ou à en-tête compressé" ;;
        53616c7465645f5f*|4c554b53babe*|6167652d656e6372797074696f6e2e6f7267*) ;; # OpenSSL, LUKS, age
        2d2d2d2d2d424547494e20504750204d455353414745*|2d2d2d2d2d424547494e20414745*) ;; # GPG et age en texte
        8[45]*|c1*|c3*|8c*|d2*) # Paquet OpenPGP : clé de session chiffrée
            if [[ -n "$cle" ]]; then gpg --batch --list-packets --list-only "$f" 2>/dev/null | grep -qi "keyid ${cle: -16}" || { signaler $CRITICAL "${nom} chiffré pour une autre clé que ${cle: -16}"; continue; }; fi ;;
        *) if [[ "$(dd if="$f" bs=1 skip=257 count=5 2>/dev/null)" == "ustar" ]]; then genre="tar en clair"; else inconnus=$((inconnus + 1)); (( inconnus <= 3 )) && signaler $WARNING "${nom} : format non reconnu"; fi ;;
    esac
    [[ -n "$genre" ]] && { clairs=$((clairs + 1)); signaler $CRITICAL "${nom} : ${genre}"; }
done <<< "$liste"
(( illisibles > 0 )) && signaler $UNKNOWN "${illisibles} fichier(s) illisible(s) par $(id -un)"
mesure fichiers "$total"
mesure fichiers_en_clair "$clairs" "" "" 1
mesure fichiers_non_reconnus "$inconnus" "" 1
conclure "${total} fichier(s) examinés, tous chiffrés"
