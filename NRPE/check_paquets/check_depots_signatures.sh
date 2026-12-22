#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_depots_signatures.sh
# Description : Vérifie que chaque dépôt de paquets exige une signature, et
#               signale les clés publiques expirées ou bientôt expirées
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_depots_signatures.sh [-w <n>] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# trusted=yes ou gpgcheck=0, ajoutés un jour pour débloquer une installation,
# laissent n'importe qui sur le chemin réseau installer ce qu'il veut en root.
# À l'inverse, une clé expirée fait échouer toutes les mises à jour d'un dépôt.
#
# Contrôles :
#   - dépôt actif sans contrôle de signature (trusted=yes, allow-insecure,
#     gpgcheck=0) → CRITICAL
#   - clé expirée → CRITICAL ; expirant dans moins de -w jours (défaut 30) →
#     WARNING
#   - clé commune à tous les dépôts (trusted.gpg, apt-key) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Dépôt interne assumé :
#   ./check_depots_signatures.sh -E 'depot\.exemple\.com'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_depots_signatures]=/usr/lib/nagios/plugins/check_depots_signatures.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

seuil_warning=30
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Expiration d'une clé avant WARNING, en jours (défaut 30)
  -E  Expression régulière des dépôts à ignorer
AIDE
}

while getopts "w:E:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$seuil_warning" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour seuil_warning : ${seuil_warning}"; exit $UNKNOWN; }

prefixe="Signature des dépôts"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

command -v gpg >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : gpg introuvable, clés non vérifiables"; exit $UNKNOWN; }
export GNUPGHOME; GNUPGHOME=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$GNUPGHOME"' EXIT
depots=0; cles=0; maintenant=$(date +%s)
# Une clé est utilisable tant que sa clé principale n'est pas expirée ; $1 : fichier, $2 : dépôt
examiner_cle() {
    local ligne fin nom reste
    while IFS=: read -r fin nom; do
        [[ -z "$nom" ]] && continue
        cles=$((cles + 1))
        [[ -z "$fin" || "$fin" == "0" ]] && continue
        reste=$(( (fin - maintenant) / 86400 ))
        if (( fin < maintenant )); then signaler $CRITICAL "clé ${nom} (${1##*/}) expirée depuis $(date -d "@$fin" +%d/%m/%Y)"
        elif (( reste < ${seuil_warning%.*} )); then signaler $WARNING "clé ${nom} (${1##*/}) expire dans ${reste} j"; fi
    done < <(gpg --batch --quiet --with-colons --show-keys "$1" 2>/dev/null | awk -F: '$1 == "pub" { f = $7; v = 1 } $1 == "uid" && v { n = $10; gsub(/\\x3a/, " ", n); gsub(/ *<.*/, "", n); print f ":" n; v = 0 }')
}
if [[ -d /etc/apt ]]; then
    # Chaque dépôt actif, ancien format (.list) et nouveau (.sources), sur une ligne : « adresse<US>options »
    actifs=$( { cat /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null | sed -nE "s/^ *deb(-src)? +(\[([^]]*)\] +)?([^ ]+) .*/\4${SEP}\3/p"
        for f in /etc/apt/sources.list.d/*.sources; do [[ -r "$f" ]] && awk -v sep="$SEP" 'BEGIN { RS = ""; FS = "\n" } { u = ""; o = ""; e = 1; for (i = 1; i <= NF; i++) { l = $i; if (l ~ /^#/) continue; if (tolower(l) ~ /^uris:/) { sub(/^[^:]*: */, "", l); u = l } else if (tolower(l) ~ /^enabled: *no/) e = 0; else if (tolower(l) ~ /^(trusted|allow-insecure):/) { gsub(/: */, "=", l); o = o " " tolower(l) } } if (u && e) print u sep o }' "$f"; done; } | sort -u)
    while IFS="$SEP" read -r adresse options; do
        [[ -z "$adresse" ]] && continue
        [[ -n "$exclusion" && "$adresse" =~ $exclusion ]] && continue
        depots=$((depots + 1))
        [[ "$options" =~ (trusted|allow-insecure)=(yes|true|1) ]] && signaler $CRITICAL "dépôt ${adresse} accepté sans signature (${BASH_REMATCH[0]})"
    done <<< "$actifs"
    globale=$(apt-config dump 2>/dev/null | grep -iE '(AllowInsecureRepositories|AllowUnauthenticated) "(1|true|yes)"' | head -1)
    [[ -n "$globale" ]] && signaler $CRITICAL "signature désactivée pour tous les dépôts (${globale%% *})"
    for f in /etc/apt/trusted.gpg /etc/apt/trusted.gpg.d/*.gpg /etc/apt/trusted.gpg.d/*.asc /etc/apt/keyrings/*.gpg /etc/apt/keyrings/*.asc /usr/share/keyrings/*.gpg; do
        [[ -s "$f" && -r "$f" && ! "$f" =~ (removed|debug|archive-removed) ]] || continue
        # Les clés d'anciennes versions livrées par la distribution expirent sans conséquence
        [[ "$f" == /usr/share/keyrings/* ]] && ! grep -rqsF "$f" /etc/apt/sources.list /etc/apt/sources.list.d && continue
        [[ "$f" == */debian-archive-* || "$f" == */ubuntu-keyring-* ]] && { cles=$((cles + 1)); continue; }
        [[ "$f" == /etc/apt/trusted.gpg ]] && signaler $WARNING "/etc/apt/trusted.gpg utilisé : ses clés valent pour tous les dépôts"
        examiner_cle "$f"
    done
elif [[ -d /etc/yum.repos.d ]]; then
    # gpgcheck vaut 0 par défaut dans DNF ; la valeur de dnf.conf s'applique aux dépôts muets
    general=$(sed -nE 's/^ *gpgcheck *= *([^ ]+).*/\1/p' /etc/dnf/dnf.conf /etc/yum.conf 2>/dev/null | head -1)
    while IFS="$SEP" read -r nom actif controle; do
        [[ -z "$nom" || "$actif" =~ ^(0|no|false|False)$ ]] && continue
        [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
        depots=$((depots + 1))
        [[ "${controle:-${general:-0}}" =~ ^(0|no|false|False)$ ]] && signaler $CRITICAL "dépôt ${nom} accepté sans signature (gpgcheck=0)"
    done < <(cat /etc/yum.repos.d/*.repo 2>/dev/null | awk -v sep="$SEP" '/^\[/ { if (n) print n sep e sep g; n = $0; gsub(/[][]/, "", n); e = 1; g = "" } /^ *enabled *=/ { sub(/.*= */, ""); e = $0 } /^ *gpgcheck *=/ { sub(/.*= */, ""); g = $0 } END { if (n) print n sep e sep g }')
    for f in /etc/pki/rpm-gpg/*; do [[ -f "$f" ]] && examiner_cle "$f"; done
else
    echo "UNKNOWN - ${prefixe} : ni apt ni dnf sur cette machine"; exit $UNKNOWN
fi
(( depots > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun dépôt actif trouvé"; exit $UNKNOWN; }
mesure depots "$depots"
mesure cles "$cles"
mesure anomalies "${#problemes[@]}" "" 1
conclure "${depots} dépôt(s) actif(s), signature exigée partout, ${cles} clé(s) valides"
