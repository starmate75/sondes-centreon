#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_certificats_fichiers.sh
# Description : Parcourt des répertoires et contrôle tous les certificats qui
#               s'y trouvent : expiration, clé privée correspondante et trop
#               lisible
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_certificats_fichiers.sh [-d <valeur>] [-w <n>] [-c <n>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le certificat du serveur web est surveillé, celui de la réplication LDAP ou
# de la liaison entre deux bases ne l'est pas : il n'écoute sur aucun port
# connu. Les autorités installées par le système (liens de /etc/ssl/certs,
# ca-bundle) sont ignorées. Pour un seul service réseau : check_certificat.sh.
#
# Droits : root, donc sudo dans la commande NRPE ; ou un compte qui lit les
# certificats
#
# Contrôles :
#   - certificat expirant dans moins de -w / -c jours (défaut 30 / 10), ou
#     expiré → CRITICAL
#   - clé privée de même nom qui ne correspond pas → CRITICAL
#   - clé privée lisible par tous → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Certificats d'une application :
#   ./check_certificats_fichiers.sh -d /etc/exemple/tls -w 45
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_certificats_fichiers]=/usr/bin/sudo /usr/lib/nagios/plugins/check_certificats_fichiers.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

repertoires="/etc/ssl/certs,/etc/pki/tls/certs,/etc/nginx,/etc/apache2,/etc/httpd,/etc/haproxy"
seuil_warning=30
seuil_critical=10
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoires à parcourir, séparés par des virgules (défaut : ceux de TLS
      et des serveurs web courants)
  -w  Expiration avant WARNING, en jours (défaut 30)
  -c  Expiration avant CRITICAL, en jours (défaut 10)
  -E  Expression régulière des fichiers à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "d:w:c:E:t:h" opt; do
    case $opt in
        d) repertoires="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in openssl timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Certificats sur disque"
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
mapfile -t dossiers < <(tr ',' '\n' <<< "$repertoires" | while IFS= read -r d; do [[ -d "$d" ]] && echo "$d"; done)
(( ${#dossiers[@]} > 0 )) || { echo "UNKNOWN - ${prefixe} : aucun de ces répertoires n'existe"; exit $UNKNOWN; }
total=0; plus_proche=""; illisibles=0
while IFS= read -r f; do
    [[ -n "$exclusion" && "$f" =~ $exclusion ]] && continue
    [[ "$f" =~ (ca-bundle|ca-certificates|ca-bundle\.trust|tls-ca-bundle) ]] && continue
    [[ -r "$f" ]] || { illisibles=$((illisibles + 1)); continue; }
    if grep -qE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----' "$f" 2>/dev/null && [[ "$(stat -c %a "$f")" =~ [4-7]$ ]]; then signaler $CRITICAL "${f} : clé privée lisible par tous"; fi
    grep -q -- '-----BEGIN CERTIFICATE-----' "$f" 2>/dev/null || continue
    infos=$(openssl x509 -noout -enddate -subject -nameopt RFC2253 -in "$f" 2>/dev/null) || continue
    total=$((total + 1)); fin=$(sed -n 's/^notAfter=//p' <<< "$infos")
    reste=$(( ($(date -d "$fin" +%s) - $(date +%s)) / 86400 ))
    [[ -z "$plus_proche" ]] || (( reste < plus_proche )) && plus_proche=$reste
    if (( reste < 0 )); then signaler $CRITICAL "${f} expiré depuis $((-reste)) j"
    elif (( reste < ${seuil_critical%.*} )); then signaler $CRITICAL "${f} expire dans ${reste} j"
    elif (( reste < ${seuil_warning%.*} )); then signaler $WARNING "${f} expire dans ${reste} j"; fi
    # Clé de même nom, à côté ou dans le répertoire « private » voisin
    base=${f%.*}; for k in "${base}.key" "${base}-key.pem" "$(dirname "$(dirname "$f")")/private/$(basename "$base").key"; do
        [[ -r "$k" && "$k" != "$f" ]] || continue
        a=$(openssl x509 -noout -pubkey -in "$f" 2>/dev/null); b=$(openssl pkey -pubout -passin pass: -in "$k" 2>/dev/null)
        [[ -n "$b" && "$a" != "$b" ]] && signaler $CRITICAL "${k} ne correspond pas à ${f##*/}"
        break
    done
done < <(timeout "$delai" find "${dossiers[@]}" -type f \( -name '*.pem' -o -name '*.crt' -o -name '*.cer' -o -name '*.key' -o -name '*.bundle' \) 2>/dev/null | sort -u)
(( illisibles > 0 )) && signaler $UNKNOWN "${illisibles} fichier(s) illisible(s) par $(id -un)"
mesure certificats "$total"
[[ -n "$plus_proche" ]] && mesure jours_restants "$plus_proche" "" "${seuil_warning}:" "${seuil_critical}:"
if (( total == 0 )) && (( ${#problemes[@]} == 0 )); then echo "UNKNOWN - ${prefixe} : aucun certificat propre à cette machine dans ces répertoires"; exit $UNKNOWN; fi
conclure "${total} certificat(s), première expiration dans ${plus_proche} j, clés conformes"
