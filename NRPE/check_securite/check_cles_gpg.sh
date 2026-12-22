#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_cles_gpg.sh
# Description : Surveille l'expiration des clés GPG d'un trousseau : signature
#               de paquets, chiffrement de sauvegardes, déploiement
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_cles_gpg.sh [-G <valeur>] [-k <valeur>] [-w <n>]
#               [-c <n>] [-S] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une clé qui expire, et les sauvegardes chiffrées s'arrêtent, ou les paquets
# signés sont refusés par tous les serveurs le même matin. Les sous-clés
# comptent autant que la clé principale : ce sont elles qui chiffrent et
# signent.
#
# Contrôles :
#   - clé ou sous-clé expirant dans moins de -w / -c jours (défaut 45 / 15),
#     expirée ou révoquée → CRITICAL
#   - clé demandée par -k absente → CRITICAL
#   - trousseau vide → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Clé de chiffrement des sauvegardes :
#   ./check_cles_gpg.sh -G /root/.gnupg -k sauvegarde@exemple.com -w 90
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_cles_gpg]=/usr/lib/nagios/plugins/check_cles_gpg.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

trousseau=""
cles=""
seuil_warning=45
seuil_critical=15
secretes=0
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -G  Répertoire du trousseau (défaut : celui du compte qui exécute la sonde)
  -k  Clés à surveiller, séparées par des virgules : empreinte, identifiant ou
      adresse (défaut : toutes)
  -w  Expiration avant WARNING, en jours (défaut 45)
  -c  Expiration avant CRITICAL, en jours (défaut 15)
  -S  Ne regarder que les clés dont la partie secrète est présente
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "G:k:w:c:St:h" opt; do
    case $opt in
        G) trousseau="$OPTARG" ;;
        k) cles="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        S) secretes=1 ;;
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
for outil in gpg timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Clés GPG"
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

[[ -z "$trousseau" || -d "$trousseau" ]] || { echo "UNKNOWN - ${prefixe} : ${trousseau} introuvable ou illisible par $(id -un)"; exit $UNKNOWN; }
options=(--batch --with-colons --fixed-list-mode); [[ -n "$trousseau" ]] && options+=(--homedir "$trousseau")
genre=--list-keys; (( secretes == 1 )) && genre=--list-secret-keys
if [[ -n "$cles" ]]; then
    liste=""
    while IFS= read -r c; do [[ -z "$c" ]] && continue; une=$(timeout "$delai" gpg "${options[@]}" "$genre" "$c" 2>/dev/null) || { signaler $CRITICAL "clé ${c} absente du trousseau"; continue; }; liste+="${une}"$'\n'; done < <(tr ',' '\n' <<< "$cles")
else executer liste gpg "${options[@]}" "$genre"; [[ -n "$liste" ]] || { echo "UNKNOWN - ${prefixe} : trousseau vide"; exit $UNKNOWN; }; fi
total=0; plus_proche=""; maintenant=$(date +%s)
while IFS="$SEP" read -r genre_cle validite identifiant fin usage nom; do
    [[ -z "$identifiant" ]] && continue
    [[ "$genre_cle" == "pub" || "$genre_cle" == "sec" ]] && total=$((total + 1))
    quoi="${nom} (${identifiant: -8}$([[ "$genre_cle" == s[us]b ]] && echo ", sous-clé ${usage/e/chiffrement}" | sed 's/sous-clé s$/sous-clé signature/;s/sous-clé a$/sous-clé authentification/'))"
    [[ "$validite" == "r" ]] && { [[ "$genre_cle" == s[us]b ]] || signaler $CRITICAL "${quoi} révoquée"; continue; }
    [[ -z "$fin" || "$fin" == "0" ]] && continue
    reste=$(( (fin - maintenant) / 86400 ))
    # Une vieille sous-clé expirée est normale tant qu'une autre, plus récente, a pris la suite
    if (( fin < maintenant )) && [[ "$genre_cle" == s[us]b ]]; then
        awk -F: -v m="$maintenant" -v p="$identifiant" -v u="$usage" '/^(pub|sec):/ { if (trouve) exit; ok = 0 } /^(sub|ssb):/ { if ($5 == p) trouve = 1; if ($2 != "r" && $12 == u && ($7 == "" || $7 > m)) ok = 1 } END { exit !(ok) }' <<< "$liste" && continue
    fi
    [[ -z "$plus_proche" ]] || (( reste < plus_proche )) && plus_proche=$reste
    if (( fin < maintenant )); then signaler $CRITICAL "${quoi} expirée depuis le $(date -d "@$fin" +%d/%m/%Y)"
    elif (( reste < ${seuil_critical%.*} )); then signaler $CRITICAL "${quoi} expire dans ${reste} j"
    elif (( reste < ${seuil_warning%.*} )); then signaler $WARNING "${quoi} expire dans ${reste} j"; fi
done < <(awk -F: -v s="$SEP" 'function vider(i) { for (i = 1; i <= n; i++) print l[i] s nom; n = 0 } /^(pub|sec):/ { vider(); nom = "" } /^(pub|sec|sub|ssb):/ { l[++n] = $1 s $2 s $5 s $7 s $12 } /^uid:/ && nom == "" { nom = $10; gsub(/\\x3a/, " ", nom); sub(/ *<.*/, "", nom) } END { vider() }' <<< "$liste")
(( total == 0 && ${#problemes[@]} == 0 )) && { echo "UNKNOWN - ${prefixe} : trousseau vide"; exit $UNKNOWN; }
mesure cles "$total"
[[ -n "$plus_proche" ]] && mesure jours_restants "$plus_proche" "" "${seuil_warning}:" "${seuil_critical}:"
conclure "${total} clé(s) valide(s)$([[ -n "$plus_proche" ]] && echo ", première expiration dans ${plus_proche} j" || echo ", sans date d'expiration")"
