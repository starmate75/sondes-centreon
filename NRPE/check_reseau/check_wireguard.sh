#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_wireguard.sh
# Description : Surveille les tunnels WireGuard : interface absente, pair muet
#               et configuration qui n'est pas montée
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_wireguard.sh [-i <valeur>] [-p <valeur>] [-A] [-w <n>]
#               [-c <n>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# WireGuard n'a pas d'état « connecté » : une interface est montée même si
# l'autre bout a disparu. Seul indice, la date du dernier échange de clés,
# renouvelé toutes les deux minutes tant qu'il y a du trafic.
#
# Sans trafic, un pair en bonne santé se tait aussi. Sont donc jugés les pairs
# réglés avec PersistentKeepalive, qui parlent toujours, et ceux qui sont
# exigés par -p ou -A.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - interface de -i absente → CRITICAL
#   - fichier /etc/wireguard/*.conf activé au démarrage mais interface absente
#     → CRITICAL
#   - pair jugé dont l'échange de clés date de plus de -w / -c secondes (défaut
#     300 / 900), ou n'a jamais eu lieu → CRITICAL
#   - pair exigé non déclaré → CRITICAL ; aucune interface → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Deux sites reliés en permanence :
#   ./check_wireguard.sh -i wg0 -p 10.220.102.71/32,10.220.102.72/32
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_wireguard]=/usr/bin/sudo /usr/lib/nagios/plugins/check_wireguard.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

interfaces=""
pairs=""
tous=0
seuil_warning=300
seuil_critical=900
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -i  Interfaces à contrôler, séparées par des virgules (défaut : toutes)
  -p  Pairs exigés, séparés par des virgules : une adresse autorisée
      (10.220.102.71/32) ou le début de la clé publique
  -A  Exiger tous les pairs déclarés
  -w  Âge du dernier échange de clés avant WARNING, en secondes (défaut 300)
  -c  Âge du dernier échange de clés avant CRITICAL, en secondes (défaut 900)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "i:p:Aw:c:t:h" opt; do
    case $opt in
        i) interfaces="$OPTARG" ;;
        p) pairs="$OPTARG" ;;
        A) tous=1 ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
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
command -v wg >/dev/null 2>&1 || { echo "UNKNOWN - wg introuvable"; exit $UNKNOWN; }

prefixe="WireGuard"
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

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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
executer brut wg show all dump
# Les clés privées et partagées ne quittent pas cette ligne
lignes=$(awk -F'\t' -v s="$SEP" 'NF == 5 { print "I" s $1 } NF == 9 { print "P" s $1 s $2 s $4 s $5 s $6 s $7 s $8 s $9 }' <<< "$brut"); brut=""
montees=$(awk -F"$SEP" '$1 == "I" { print $2 }' <<< "$lignes" | sort)
for i in ${interfaces//,/ }; do grep -qxF "$i" <<< "$montees" || signaler $CRITICAL "interface ${i} absente"; done
for f in /etc/systemd/system/*.target.wants/wg-quick@*.service; do
    [[ -e "$f" || -L "$f" ]] || continue
    i=${f##*wg-quick@}; i=${i%.service}; [[ -n "$interfaces" && ",${interfaces}," != *",${i},"* ]] && continue
    grep -qxF "$i" <<< "$montees" || [[ ",${interfaces}," == *",${i},"* ]] || signaler $CRITICAL "${i} activée au démarrage mais non montée"
done
[[ -n "$montees" || ${#problemes[@]} -gt 0 ]] || { echo "UNKNOWN - ${prefixe} : aucune interface WireGuard"; exit $UNKNOWN; }
maintenant=$(date +%s); total=0; juges=0; vifs=0; pire=0; recu=0; emis=0; trouves=","
while IFS="$SEP" read -r _ i cle extremite autorisees echange rx tx maintien; do
    [[ -z "$cle" ]] && continue
    [[ -n "$interfaces" && ",${interfaces}," != *",${i},"* ]] && continue
    total=$((total + 1)); recu=$((recu + rx)); emis=$((emis + tx)); exige=$tous
    for p in ${pairs//,/ }; do [[ ",${autorisees}," == *",${p},"* || "$cle" == "$p"* ]] && { exige=1; trouves+="${p},"; }; done
    age=$(( echange > 0 ? maintenant - echange : -1 )); (( age >= 0 && age < 180 )) && vifs=$((vifs + 1))
    [[ -n "$pairs" && "$exige" == "0" ]] && continue
    [[ "$exige" == "0" && "$maintien" == "off" ]] && continue
    juges=$((juges + 1)); nom="${i} : pair ${autorisees%%,*}"
    [[ "$autorisees" == "(none)" ]] && nom="${i} : pair ${cle:0:8}…"
    if (( age < 0 )); then signaler $CRITICAL "${nom} jamais joint (${extremite/(none)/adresse inconnue})"; continue; fi
    (( age > pire )) && pire=$age
    comparer "$age" "$seuil_warning" "$seuil_critical" "${nom} muet depuis $(duree "$age")"
done <<< "$(grep '^P' <<< "$lignes")"
for p in ${pairs//,/ }; do [[ "$trouves" == *",${p},"* ]] || signaler $CRITICAL "pair ${p} non déclaré"; done
mesure pairs "$total"
mesure pairs_actifs "$vifs"
mesure echange_le_plus_ancien "$pire" "s" "$seuil_warning" "$seuil_critical"
mesure octets_recus "$recu" "c"
mesure octets_emis "$emis" "c"
conclure "$(grep -c . <<< "$montees") interface(s), ${vifs} pair(s) actif(s) sur ${total}, ${juges} suivi(s)"
