#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dns_soa.sh
# Description : Vérifie la cohérence d'une zone DNS sur tous ses serveurs
#               faisant autorité : même numéro de série SOA partout,
#               réponse réellement autoritaire (pas de délégation boiteuse),
#               et concordance entre les NS délégués par la zone parente et
#               les NS déclarés dans la zone
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_dns_soa.sh <zone> [-n <serveurs>] [-s <resolveur>]
#               [-t <timeout>] [-C] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un secondaire dont les transferts de zone échouent (NOTIFY filtré, ACL de
# transfert, clé TSIG changée) continue de répondre avec l'ancienne version
# de la zone jusqu'à l'expiration du SOA, souvent plusieurs semaines. Les
# résolveurs choisissant un serveur au hasard, une modification n'est alors
# visible que pour une partie des clients : panne intermittente, très longue
# à diagnostiquer, qu'une sonde de résolution classique ne voit qu'une
# fois sur deux.
#
# Contrôles :
#   - serveur muet, REFUSED ou réponse sans bit AA (délégation boiteuse) → CRITICAL
#   - numéros de série différents entre serveurs                         → WARNING
#     (CRITICAL avec -C ; un écart passager suit chaque modification, le
#     nombre de contrôles avant notification l'absorbe)
#   - NS délégués par le parent ≠ NS déclarés dans la zone               → WARNING
#
# Zone interne sans délégation publique (DNS Active Directory, BIND interne) :
# -n donne la liste des serveurs à comparer, le contrôle de délégation est
# alors sans objet.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut :
#   ./check_dns_soa.sh exemple.fr
#
#   Écart de série remonté en CRITICAL :
#   ./check_dns_soa.sh exemple.fr -C
#
#   Zone Active Directory servie par trois contrôleurs de domaine :
#   ./check_dns_soa.sh ad.exemple.lan -n 10.32.72.189,10.32.72.190,10.32.72.191
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_dns_soa.sh $_HOSTDOMAINE$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

zone=""
serveurs_imposes=""
resolveur=""
delai=5
ecart_critique=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <zone> [options]

  <zone>  Zone DNS à contrôler (premier argument)
  -n  Serveurs à comparer, séparés par des virgules (zone interne, sans délégation publique)
  -s  Résolveur utilisé pour trouver les serveurs (défaut : celui du système)
  -t  Délai par requête DNS en secondes (défaut 5)
  -C  Remonter un écart de numéro de série en CRITICAL au lieu de WARNING
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    zone=${1%.}
    shift
fi

while getopts "n:s:t:Ch" opt; do
    case $opt in
        n) serveurs_imposes="$OPTARG" ;;
        s) resolveur="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        C) ecart_critique=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$zone" ]] && { echo "UNKNOWN - Zone manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (la zone doit être le premier argument)"; exit $UNKNOWN; }
command -v dig >/dev/null 2>&1 || { echo "UNKNOWN - dig introuvable (bind-utils / bind9-dnsutils)"; exit $UNKNOWN; }

options_dig=(+time="$delai" +tries=2)
cible_resolveur=()
[[ -n "$resolveur" ]] && cible_resolveur=("@${resolveur}")

# Résout un nom de serveur en adresse IPv4, à défaut IPv6
adresse_de() {
    local adresse
    [[ "$1" =~ ^[0-9.]+$ || "$1" == *:* ]] && { echo "$1"; return; }
    adresse=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short A "$1" 2>/dev/null | grep -m1 -E '^[0-9.]+$')
    [[ -z "$adresse" ]] && adresse=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short AAAA "$1" 2>/dev/null | grep -m1 ':')
    echo "$adresse"
}

# ── NS délégués par la zone parente ────────────────────────────────────────
if [[ -n "$serveurs_imposes" ]]; then
    ns_parent=$(tr ',' '\n' <<< "$serveurs_imposes" | grep . | sort -u)
else
    parent=${zone#*.}
    [[ "$parent" == "$zone" ]] && parent="."
    ns_parent=""
    for serveur_parent in $(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short NS "$parent" 2>/dev/null | head -3); do
        adresse=$(adresse_de "$serveur_parent")
        [[ -z "$adresse" ]] && continue
        ns_parent=$(dig "${options_dig[@]}" +norec +noall +authority +answer "@${adresse}" NS "$zone" 2>/dev/null \
                    | awk -v z="${zone}." 'tolower($1) == tolower(z) && $4 == "NS" { print tolower($5) }' | sed 's/\.$//' | sort -u)
        [[ -n "$ns_parent" ]] && break
    done
    [[ -z "$ns_parent" ]] && { echo "UNKNOWN - SOA ${zone} : délégation introuvable chez la zone parente ${parent}"; exit $UNKNOWN; }
fi

etat=$OK
problemes=()
declare -A series
ns_zone=""

# ── Interrogation directe de chaque serveur délégué ────────────────────────
for ns in $ns_parent; do
    adresse=$(adresse_de "$ns")
    if [[ -z "$adresse" ]]; then
        etat=$CRITICAL; problemes+=("${ns} sans adresse"); continue
    fi
    reponse=$(dig "${options_dig[@]}" +norec "@${adresse}" SOA "$zone" 2>&1)
    statut=$(grep -oE 'status: [A-Z]+' <<< "$reponse" | head -1 | cut -d' ' -f2)
    if [[ -z "$statut" ]]; then
        etat=$CRITICAL; problemes+=("${ns} ne répond pas"); continue
    fi
    if [[ "$statut" != "NOERROR" ]]; then
        etat=$CRITICAL; problemes+=("${ns} répond ${statut}"); continue
    fi
    if ! grep -qE 'flags:[a-z ]* aa[ ;]' <<< "$reponse"; then
        etat=$CRITICAL; problemes+=("${ns} ne fait pas autorité (délégation boiteuse)"); continue
    fi
    serie=$(awk -v z="${zone}." 'tolower($1) == tolower(z) && $4 == "SOA" { print $7; exit }' <<< "$reponse")
    [[ -z "$serie" ]] && { etat=$CRITICAL; problemes+=("${ns} sans SOA"); continue; }
    series["$ns"]=$serie
    if [[ -z "$ns_zone" ]]; then
        ns_zone=$(dig "${options_dig[@]}" +norec +noall +answer "@${adresse}" NS "$zone" 2>/dev/null \
                  | awk '$4 == "NS" { print tolower($5) }' | sed 's/\.$//' | sort -u)
    fi
done

nb_ns=$(wc -w <<< "$ns_parent")
nb_series=$(printf '%s\n' "${series[@]}" | grep -c .)
series_distinctes=$(printf '%s\n' "${series[@]}" | grep . | sort -un)
nb_distinctes=$(grep -c . <<< "$series_distinctes")
serie_max=$(tail -1 <<< "$series_distinctes")

if (( nb_distinctes > 1 )); then
    retard=""
    for ns in "${!series[@]}"; do
        [[ "${series[$ns]}" != "$serie_max" ]] && retard+="${ns}=${series[$ns]}, "
    done
    if (( ecart_critique == 1 )); then
        etat=$CRITICAL
    else
        (( etat < WARNING )) && etat=$WARNING
    fi
    problemes+=("série ${serie_max} non propagée : ${retard%, }")
fi

if [[ -z "$serveurs_imposes" && -n "$ns_zone" && "$ns_zone" != "$ns_parent" ]]; then
    (( etat < WARNING )) && etat=$WARNING
    problemes+=("NS du parent ($(echo $ns_parent)) ≠ NS de la zone ($(echo $ns_zone))")
fi

texte_delegation=", délégation cohérente"
[[ -n "$serveurs_imposes" ]] && texte_delegation=""

perfdata="'serveurs'=${nb_ns};;;0 'serveurs_ok'=${nb_series};;;0 'series_distinctes'=${nb_distinctes:-0};1;;0"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - SOA ${zone} : ${detail% / } | ${perfdata}"
    exit $etat
fi

echo "OK - SOA ${zone} : série ${serie_max} sur les ${nb_ns} serveurs faisant autorité${texte_delegation} | ${perfdata}"
exit $OK
