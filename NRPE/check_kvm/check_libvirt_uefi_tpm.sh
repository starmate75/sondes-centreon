#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_uefi_tpm.sh
# Description : Vérifie que les machines libvirt en UEFI ou avec un TPM virtuel
#               ont tout ce qu'il faut pour redémarrer : micrologiciel,
#               variables NVRAM, état du TPM, swtpm
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_uefi_tpm.sh [-u <valeur>] [-E <valeur>] [-S]
#               [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une machine copiée sans son fichier NVRAM démarre sur un micrologiciel vierge
# et ne trouve plus son disque. Un Windows 11 restauré sans l'état de son TPM
# virtuel réclame sa clé BitLocker. Ces fichiers sont hors des disques, et
# rarement dans les sauvegardes.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - micrologiciel (loader) absent de l'hôte → CRITICAL
#   - fichier NVRAM absent : machine en marche → CRITICAL, puisqu'elle ne
#     redémarrera pas à l'identique ; arrêtée et jamais lancée → ignoré
#   - TPM émulé sans swtpm installé → CRITICAL ; état du TPM absent → CRITICAL
#   - avec -S, machine UEFI sans démarrage sécurisé → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Parc Windows 11 :
#   ./check_libvirt_uefi_tpm.sh -S -E '^essai'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_libvirt_uefi_tpm]=/usr/bin/sudo /usr/lib/nagios/plugins/check_libvirt_uefi_tpm.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

uri="qemu:///system"
exclusion=""
demarrage_securise=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Connexion libvirt (défaut qemu:///system)
  -E  Expression régulière des domaines à ignorer
  -S  Exiger le démarrage sécurisé sur les machines UEFI
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "u:E:St:h" opt; do
    case $opt in
        u) uri="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        S) demarrage_securise=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable"; exit $UNKNOWN; }

prefixe="UEFI et TPM virtuels"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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
executer domaines virsh -c "$uri" list --all --name
total=0; uefi=0; tpm=0
while IFS= read -r domaine; do
    [[ -z "$domaine" ]] && continue
    [[ -n "$exclusion" && "$domaine" =~ $exclusion ]] && continue
    total=$((total + 1))
    codes_admis="0|1"; executer xml virsh -c "$uri" dumpxml --inactive "$domaine"
    # Une machine éphémère n'a pas de définition durable
    (( code_retour == 0 )) || executer xml virsh -c "$uri" dumpxml "$domaine"
    [[ -n "$xml" ]] || { signaler $UNKNOWN "${domaine} : définition illisible"; continue; }
    executer situation virsh -c "$uri" domstate "$domaine"
    chargeur=$(sed -nE "s/.*<loader[^>]*>([^<]+)<\/loader>.*/\1/p" <<< "$xml" | head -n 1)
    variables=$(sed -nE "s/.*<nvram[^>]*>([^<]+)<\/nvram>.*/\1/p" <<< "$xml" | head -n 1)
    if [[ -n "$chargeur" && "$xml" == *"type='pflash'"* ]] || grep -q "<os firmware='efi'" <<< "$xml"; then
        uefi=$((uefi + 1))
        [[ -n "$chargeur" && ! -e "$chargeur" ]] && signaler $CRITICAL "${domaine} : micrologiciel ${chargeur} absent, la machine ne démarrera pas"
        if [[ -n "$variables" && ! -e "$variables" ]]; then
            [[ "$situation" == running* || "$situation" == paused* ]] && signaler $CRITICAL "${domaine} : variables UEFI disparues (${variables})"
        fi
        if (( demarrage_securise == 1 )) && ! grep -qE "secure='yes'|<feature enabled='yes' name='secure-boot'" <<< "$xml"; then signaler $WARNING "${domaine} : UEFI sans démarrage sécurisé"; fi
    fi
    if grep -q "<backend type='emulator'" <<< "$xml"; then
        tpm=$((tpm + 1)); uuid=$(sed -nE 's/.*<uuid>([^<]+)<.*/\1/p' <<< "$xml" | head -n 1)
        command -v swtpm >/dev/null 2>&1 || signaler $CRITICAL "${domaine} : TPM virtuel, mais swtpm n'est pas installé"
        etat_tpm=$(sed -nE "s/.*<source type='(dir|file)' path='([^']+)'.*/\2/p" <<< "$xml" | head -n 1); etat_tpm=${etat_tpm:-/var/lib/libvirt/swtpm/${uuid}}
        if [[ "$uri" == *system* ]] && [[ "$situation" == running* && ! -e "$etat_tpm" ]]; then signaler $CRITICAL "${domaine} : état du TPM virtuel disparu (${etat_tpm})"; fi
    fi
done <<< "$domaines"
mesure domaines "$total"
mesure domaines_uefi "$uefi"
mesure domaines_tpm "$tpm"
conclure "${total} domaine(s), dont ${uefi} en UEFI et ${tpm} avec TPM virtuel, prêts à redémarrer"
