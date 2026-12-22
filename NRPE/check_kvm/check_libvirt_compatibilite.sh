#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_compatibilite.sh
# Description : Vérifie qu'un hyperviseur saurait recevoir les machines d'un
#               autre : modèle de processeur, type de machine et réseaux
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_compatibilite.sh [-u <valeur>] [-d <valeur>]
#               [-E <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le second hyperviseur, acheté deux ans plus tard, n'a pas le même processeur
# ; ou il est resté sur une version de QEMU qui ne connaît pas le type de
# machine des plus récentes. La migration est refusée le jour où il faut vider
# le premier. Rien n'est migré : la sonde compare les définitions.
#
# Droits : root, ou un compte du groupe libvirt
#
# Contrôles :
#   - processeur de la machine non accepté par la destination → CRITICAL
#   - type de machine (pc-q35-…) inconnu de la destination → CRITICAL
#   - processeur en host-passthrough : la destination doit être identique →
#     WARNING
#   - réseau ou pont absent de la destination → CRITICAL
#   - destination injoignable → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Second hyperviseur, joint par clé SSH :
#   ./check_libvirt_compatibilite.sh -d qemu+ssh://sonde@srv-exemple/system
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_libvirt_compatibilite]=/usr/lib/nagios/plugins/check_libvirt_compatibilite.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

uri="qemu:///system"
destination=""
exclusion=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -u  Hyperviseur où tournent les machines (défaut qemu:///system)
  -d  Hyperviseur qui devrait les recevoir, par exemple
      qemu+ssh://sonde@srv-exemple/system
  -E  Expression régulière des domaines à ignorer
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "u:d:E:t:h" opt; do
    case $opt in
        u) uri="$OPTARG" ;;
        d) destination="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable"; exit $UNKNOWN; }

prefixe="Compatibilité de migration"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""
journal_erreurs=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs"' EXIT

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

[[ -n "$destination" ]] || { echo "UNKNOWN - Hyperviseur de destination manquant (-d)"; exit $UNKNOWN; }
executer domaines virsh -c "$uri" list --name
executer capacites virsh -c "$destination" capabilities
types=$(sed -nE "s/.*<machine[^>]*>([^<]+)<\/machine>.*/\1/p" <<< "$capacites" | sort -u)
canoniques=$(sed -nE "s/.*canonical='([^']+)'.*/\1/p" <<< "$capacites" | sort -u)
executer reseaux virsh -c "$destination" net-list --name
codes_admis="0|1"; executer cartes virsh -c "$destination" iface-list --all
total=0; bloquees=0; travail=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -f "$journal_erreurs" "$travail"' EXIT
while IFS= read -r domaine; do
    [[ -z "$domaine" ]] && continue
    [[ -n "$exclusion" && "$domaine" =~ $exclusion ]] && continue
    total=$((total + 1)); refus=""
    executer xml virsh -c "$uri" dumpxml --migratable "$domaine"
    [[ -n "$xml" ]] || { signaler $UNKNOWN "${domaine} : définition illisible"; continue; }
    machine=$(sed -nE "s/.*<type[^>]*machine='([^']+)'.*/\1/p" <<< "$xml" | head -n 1)
    [[ -n "$machine" ]] && ! grep -qxF "$machine" <<< "${types}"$'\n'"${canoniques}" && refus+=", type de machine ${machine} inconnu"
    if grep -q "<cpu mode='host-passthrough'" <<< "$xml"; then signaler $WARNING "${domaine} : processeur en host-passthrough, migration sûre seulement vers un hôte identique"
    elif grep -q '<cpu ' <<< "$xml"; then
        printf '%s\n' "$xml" > "$travail"; executer verdict virsh -c "$destination" hypervisor-cpu-compare "$travail"
        if (( code_retour != 0 )); then
            if grep -qiE 'incompatible|not provided' <<< "${verdict}$(cat "$journal_erreurs")"; then refus+=", processeur $(sed -nE "s/.*<model[^>]*>([^<]+)<.*/\1/p" <<< "$xml" | head -n 1) non accepté"
            else signaler $UNKNOWN "${domaine} : comparaison de processeur impossible ($(tail -n 1 "$journal_erreurs" | cut -c1-90))"; fi
        fi
    fi
    while IFS= read -r reseau; do [[ -n "$reseau" ]] && ! grep -qxF "$reseau" <<< "$(sed 's/ *$//' <<< "$reseaux")" && refus+=", réseau ${reseau} absent"; done < <(sed -nE "s/.*<source network='([^']+)'.*/\1/p" <<< "$xml" | sort -u)
    # La liste des cartes n'est servie que si le pilote d'interface est présent
    if [[ -n "$cartes" ]]; then while IFS= read -r pont; do [[ -n "$pont" ]] && ! awk '{ print $1 }' <<< "$cartes" | grep -qxF "$pont" && ! grep -qF "name='${pont}'" <<< "$xml" && refus+=", pont ${pont} absent"; done < <(sed -nE "s/.*<source bridge='([^']+)'.*/\1/p" <<< "$xml" | sort -u); fi
    [[ -n "$refus" ]] && { bloquees=$((bloquees + 1)); signaler $CRITICAL "${domaine} : ${refus#, }"; }
done <<< "$domaines"
mesure machines "$total"
mesure machines_incompatibles "$bloquees" "" "" 1
conclure "${total} machine(s) en marche, toutes acceptées par la destination"
