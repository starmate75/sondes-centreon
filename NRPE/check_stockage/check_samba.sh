#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_samba.sh
# Description : Contrôle un serveur de fichiers Samba : démons, configuration,
#               partages réellement accessibles, sessions et verrous en cours
# Version     : 1.1
# Modif       : 1.1 : tableau des états renommé, il masquait une variable
# Usage       : ./check_samba.sh [-p <valeur>] [-w <n>] [-c <n>] [-v <n>]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# smbd tourne, le port 445 répond, et un partage a disparu : une ligne mal
# écrite dans smb.conf, ou un disque qui n'est pas monté derrière le chemin.
# Samba n'en dit rien, l'utilisateur voit « réseau introuvable ».
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - smbd arrêté ou configuration refusée → CRITICAL
#   - partage exigé par -p absent, chemin d'un partage inexistant → CRITICAL
#   - protocole SMB1 accepté (server min protocol) → WARNING
#   - sessions ≥ -w / -c, fichiers verrouillés ≥ -v (facultatifs)
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux partages essentiels :
#   ./check_samba.sh -p commun,compta -w 200
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_samba]=/usr/bin/sudo /usr/lib/nagios/plugins/check_samba.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

partages=""
seuil_warning=""
seuil_critical=""
verrous=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -p  Partages exigés, séparés par des virgules (facultatif)
  -w  Sessions avant WARNING (facultatif)
  -c  Sessions avant CRITICAL (facultatif)
  -v  Fichiers verrouillés avant WARNING (facultatif)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "p:w:c:v:t:h" opt; do
    case $opt in
        p) partages="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        v) verrous="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical verrous delai; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in testparm timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Samba"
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
    local -a etats=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${etats[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

exiger_root
journal_erreurs_samba=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs_samba"' EXIT
pgrep -x smbd >/dev/null || { signaler $CRITICAL "smbd arrêté"; conclure ""; }
configuration=$(timeout "$delai" testparm -s 2>"$journal_erreurs_samba" </dev/null) || { signaler $CRITICAL "configuration refusée : $(grep -iE 'error|unknown' "$journal_erreurs_samba" | head -1 | cut -c1-140)"; conclure ""; }
inconnus=$(grep -ciE 'unknown parameter|ignoring' "$journal_erreurs_samba")
(( inconnus > 0 )) && signaler $WARNING "${inconnus} ligne(s) ignorée(s) dans smb.conf : $(grep -iE 'unknown parameter|ignoring' "$journal_erreurs_samba" | head -1 | cut -c1-120)"
minimum=$(timeout "$delai" testparm -s --parameter-name='server min protocol' 2>/dev/null </dev/null)
[[ "$minimum" =~ ^(NT1|CORE|COREPLUS|LANMAN1|LANMAN2|SMB1)$ ]] && signaler $WARNING "protocole SMB1 accepté (server min protocol = ${minimum})"
total=0; noms=","
while IFS=$'\t' read -r nom chemin; do
    [[ -z "$nom" ]] && continue
    total=$((total + 1)); noms+="${nom,,},"
    # Un chemin à variable (%U, %S) dépend de l'utilisateur : rien à vérifier
    [[ -z "$chemin" || "$chemin" == *%* ]] && continue
    [[ -d "$chemin" ]] || signaler $CRITICAL "partage ${nom} : ${chemin} n'existe pas"
done < <(awk '/^\[/ { if (n) print n "\t" p; n = substr($0, 2, length($0) - 2); p = "" } /^[ \t]*path = / { sub(/^[ \t]*path = /, ""); p = $0 } END { if (n) print n "\t" p }' <<< "$configuration" | grep -viE '^(global|printers|print\$)')
# Négociation réelle si smbclient est là, simple ouverture du port sinon
if command -v smbclient >/dev/null 2>&1; then
    essai=$(timeout "$delai" smbclient -N -g -L 127.0.0.1 2>&1 </dev/null)
    grep -qE 'NT_STATUS_(CONNECTION_REFUSED|IO_TIMEOUT|HOST_UNREACHABLE)|Connection to .* failed' <<< "$essai" && signaler $CRITICAL "le port 445 ne répond pas ($(tail -n 1 <<< "$essai" | cut -c1-100))"
else
    timeout "$delai" bash -c 'exec 3<>/dev/tcp/127.0.0.1/445' 2>/dev/null || signaler $CRITICAL "le port 445 ne répond pas"
fi
if [[ -n "$partages" ]]; then for p in $(tr ',' ' ' <<< "$partages"); do [[ "$noms" == *",${p,,},"* ]] || signaler $CRITICAL "partage ${p} absent"; done; fi
sessions=$(timeout "$delai" smbstatus -b -f 2>/dev/null </dev/null | awk '/^-+$/ { s = 1; next } s && NF >= 4 && $1 ~ /^[0-9:]+$/' | wc -l)
verrouilles=$(timeout "$delai" smbstatus -L -f 2>/dev/null </dev/null | awk '/^-+$/ { s = 1; next } s && NF >= 6 && $1 ~ /^[0-9:]+$/' | wc -l)
comparer "$sessions" "$seuil_warning" "$seuil_critical" "${sessions} session(s) ouverte(s)"
comparer "$verrouilles" "$verrous" "" "${verrouilles} fichier(s) verrouillé(s)"
mesure partages "$total"
mesure sessions "$sessions" "" "$seuil_warning" "$seuil_critical"
mesure fichiers_verrouilles "$verrouilles" "" "$verrous"
conclure "${total} partage(s) valides, ${sessions} session(s), ${verrouilles} fichier(s) verrouillé(s)"
