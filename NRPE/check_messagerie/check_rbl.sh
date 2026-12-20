#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_rbl.sh
# Description : Vérifie qu'une adresse IP publique n'est pas inscrite sur les
#               listes noires anti-spam. Une inscription bloque silencieusement
#               tous les courriels sortants du domaine
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_rbl.sh -i <adresse_ip> [-r <listes>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# Listes largement consultées par les serveurs de réception
readonly LISTES_DEFAUT="zen.spamhaus.org,bl.spamcop.net,b.barracudacentral.org,dnsbl.sorbs.net,psbl.surriel.com"

adresse=""
listes=""
seuil_warning=1
seuil_critical=2
libelle=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -i <adresse_ip> [options]

  -i  Adresse IPv4 publique à vérifier (obligatoire)
  -r  Listes à interroger, séparées par des virgules
      (défaut : ${LISTES_DEFAUT})
  -w  Seuil warning en nombre d'inscriptions (défaut 1)
  -c  Seuil critical (défaut 2)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum par liste, en secondes (défaut 10)

Certaines listes refusent les requêtes venant des résolveurs publics : depuis un
tel résolveur, les réponses peuvent être faussées.
AIDE
}

while getopts "i:r:w:c:l:t:h" opt; do
    case $opt in
        i) adresse="$OPTARG" ;;
        r) listes="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$adresse" ]] && { echo "UNKNOWN - Adresse IP manquante (-i)"; exit $UNKNOWN; }
[[ ! "$adresse" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "UNKNOWN - Adresse IPv4 invalide : ${adresse}"; exit $UNKNOWN; }
command -v dig >/dev/null 2>&1 || command -v host >/dev/null 2>&1 || \
    { echo "UNKNOWN - dig ou host requis (paquet dnsutils)"; exit $UNKNOWN; }
[[ -z "$listes" ]] && listes="$LISTES_DEFAUT"
[[ -z "$libelle" ]] && libelle="Listes noires ${adresse}"

# Les listes DNSBL s'interrogent sur l'adresse inversée
IFS='.' read -r a b c d <<< "$adresse"
inverse="${d}.${c}.${b}.${a}"

inscrites=""
interrogees=0
erreurs=0

IFS=',' read -ra tableau <<< "$listes"
for liste in "${tableau[@]}"; do
    liste=$(echo "$liste" | tr -d ' ')
    [[ -z "$liste" ]] && continue
    interrogees=$((interrogees + 1))

    if command -v dig >/dev/null 2>&1; then
        reponse=$(timeout "$delai" dig +short +time=2 +tries=1 "${inverse}.${liste}" A 2>/dev/null)
        code=$?
    else
        reponse=$(timeout "$delai" host -t A "${inverse}.${liste}" 2>/dev/null | grep 'has address' | awk '{print $NF}')
        code=$?
    fi

    if [[ $code -eq 124 ]]; then
        erreurs=$((erreurs + 1))
        continue
    fi
    # Une réponse en 127.0.0.x signale une inscription ; l'absence de réponse est saine
    if echo "$reponse" | grep -qE '^127\.'; then
        code_retour=$(echo "$reponse" | head -1)
        inscrites+="${liste}(${code_retour}) "
    fi
done

nombre=$(echo "$inscrites" | wc -w)
perfdata="'inscriptions'=${nombre};${seuil_warning};${seuil_critical};0 'listes_interrogees'=${interrogees};;;0 'listes_injoignables'=${erreurs};;;0"

if [[ "$erreurs" -eq "$interrogees" ]]; then
    echo "UNKNOWN - ${libelle} : aucune liste n'a répondu (résolveur bloqué ?)"
    exit $UNKNOWN
fi
if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : inscrite sur ${nombre} liste(s) — $(echo "$inscrites" | cut -c1-150)| ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : inscrite sur ${nombre} liste(s) — $(echo "$inscrites" | cut -c1-150)| ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : absente des ${interrogees} liste(s) interrogée(s) | ${perfdata}"
exit $OK
