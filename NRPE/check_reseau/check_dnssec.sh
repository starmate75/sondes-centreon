#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dnssec.sh
# Description : Vérifie la signature DNSSEC d'une zone : validation complète
#               de la chaîne de confiance (delv), correspondance entre les DS
#               publiés chez le parent et les clés KSK de la zone, présence et
#               échéance des signatures RRSIG sur chaque serveur faisant
#               autorité
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_dnssec.sh <zone> [-r <types>] [-w <%>] [-c <%>]
#               [-s <resolveur>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une zone DNSSEC ne tombe pas en panne, elle EXPIRE : si le signataire
# cesse de re-signer (clé perdue, tâche arrêtée, transfert de zone figé sur
# un secondaire), les RRSIG atteignent leur date de fin et tous les
# résolveurs validants (Google, Cloudflare, la plupart des FAI) répondent
# SERVFAIL. Le domaine disparaît d'Internet alors que les serveurs DNS
# répondent toujours et que les sondes de résolution non validantes restent
# vertes. Même effet après un changement de clé KSK sans mise à jour du DS
# chez le bureau d'enregistrement.
#
# Contrôles :
#   - delv ne valide pas la zone (bogus, SERVFAIL)            → CRITICAL
#   - DS chez le parent sans KSK correspondante dans la zone  → CRITICAL
#   - KSK présente mais aucun DS chez le parent (îlot)        → WARNING
#   - serveur faisant autorité muet ou sans RRSIG             → CRITICAL
#   - signature consommée au-delà de -w / -c                 → WARNING / CRITICAL
# Les échéances sont lues sur CHAQUE serveur faisant autorité, interrogé
# directement : un secondaire dont le transfert est bloqué sert des
# signatures de plus en plus vieilles alors que le primaire est sain.
#
# Les seuils portent sur la PART RESTANTE de la durée de vie de chaque
# signature (expiration - création), pas sur un nombre de jours : OVH signe
# pour 30 jours, Cloudflare signe à la volée pour environ 50 heures. Un seuil
# fixe de 7 jours laisserait OVH vert jusqu'au dernier moment ou mettrait
# Cloudflare en CRITICAL permanent. Défaut 25 % / 10 % : J-7,5 / J-3 chez OVH,
# H-12 / H-5 chez Cloudflare.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle par défaut (SOA et DNSKEY, alerte à 25 % et 10 % de validité restante) :
#   ./check_dnssec.sh exemple.fr
#
#   En contrôlant aussi les signatures des enregistrements A et MX :
#   ./check_dnssec.sh exemple.fr -r SOA,DNSKEY,A,MX
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_dnssec.sh $_HOSTDOMAINE$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

zone=""
types="SOA,DNSKEY"
seuil_warning=25
seuil_critical=10
resolveur=""
delai=5

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <zone> [options]

  <zone>  Zone DNS à contrôler (premier argument)
  -r  Types d'enregistrements dont les RRSIG sont contrôlés (défaut SOA,DNSKEY)
  -w  Part restante de la durée de vie d'une signature avant WARNING, en % (défaut 25)
  -c  Part restante de la durée de vie d'une signature avant CRITICAL, en % (défaut 10)
  -s  Résolveur validant pour delv et la recherche des NS/DS (défaut : celui du système)
  -t  Délai par requête DNS en secondes (défaut 5)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    zone=${1%.}
    shift
fi

while getopts "r:w:c:s:t:h" opt; do
    case $opt in
        r) types="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) resolveur="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$zone" ]] && { echo "UNKNOWN - Zone manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (la zone doit être le premier argument)"; exit $UNKNOWN; }
for outil in dig delv; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable (bind-utils / bind9-dnsutils)"; exit $UNKNOWN; }
done

options_dig=(+time="$delai" +tries=2)
cible_resolveur=()
[[ -n "$resolveur" ]] && cible_resolveur=("@${resolveur}")

# ── Validation de bout en bout ─────────────────────────────────────────────
validation=$(timeout $((delai * 4)) delv "${cible_resolveur[@]}" +nocomments +nottl "$zone" SOA 2>&1)
if ! grep -q 'fully validated' <<< "$validation"; then
    if grep -q 'unsigned answer' <<< "$validation"; then
        echo "UNKNOWN - DNSSEC ${zone} : zone non signée (aucune chaîne de confiance)"
        exit $UNKNOWN
    fi
    cause=$(grep -m1 -E 'resolution failed|validation|broken trust|no valid|SERVFAIL|timed out' <<< "$validation" | sed 's/^;; *//' | cut -c1-150)
    echo "CRITICAL - DNSSEC ${zone} : validation en échec, la zone est injoignable pour les résolveurs validants (${cause:-réponse delv inattendue}) | 'validee'=0;;;0;1"
    exit $CRITICAL
fi

etat=$OK
problemes=()

# ── DS du parent face aux KSK de la zone ───────────────────────────────────
ds_tags=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short DS "$zone" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { print $1 }' | sort -u)
ksk_tags=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +multi +noall +answer DNSKEY "$zone" 2>/dev/null \
           | awk '/; KSK;/ { for (i = 1; i <= NF; i++) if ($i == "id") { gsub(/[^0-9]/, "", $(i + 2)); print $(i + 2) } }' | sort -u)
if [[ -n "$ds_tags" ]]; then
    communs=$(comm -12 <(echo "$ds_tags") <(echo "$ksk_tags"))
    if [[ -z "$communs" ]]; then
        etat=$CRITICAL
        problemes+=("aucun DS du parent ($(echo $ds_tags)) ne correspond à une KSK de la zone ($(echo ${ksk_tags:-aucune}))")
    fi
elif [[ -n "$ksk_tags" ]]; then
    (( etat < WARNING )) && etat=$WARNING
    problemes+=("KSK $(echo $ksk_tags) sans DS chez le parent (zone signée hors chaîne de confiance)")
fi

# ── Signatures sur chaque serveur faisant autorité ─────────────────────────
serveurs=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short NS "$zone" 2>/dev/null | sed 's/\.$//' | sort -u)
[[ -z "$serveurs" ]] && { echo "UNKNOWN - DNSSEC ${zone} : aucun serveur NS trouvé"; exit $UNKNOWN; }

# Convertit une date RRSIG (AAAAMMJJHHMMSS, UTC) en epoch
vers_epoch() {
    TZ=UTC date -d "${1:0:8} ${1:8:2}:${1:10:2}:${1:12:2}" +%s 2>/dev/null
}

maintenant=$(date +%s)
part_min=""
echeance_min=""
detail_min=""
nb_ns=0
IFS=',' read -ra liste_types <<< "$types"
for ns in $serveurs; do
    nb_ns=$((nb_ns + 1))
    adresse=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short A "$ns" 2>/dev/null | grep -m1 -E '^[0-9.]+$')
    [[ -z "$adresse" ]] && adresse=$(dig "${options_dig[@]}" "${cible_resolveur[@]}" +short AAAA "$ns" 2>/dev/null | grep -m1 ':')
    if [[ -z "$adresse" ]]; then
        etat=$CRITICAL; problemes+=("${ns} sans adresse"); continue
    fi
    for type in "${liste_types[@]}"; do
        reponse=$(dig "${options_dig[@]}" +norec +dnssec +noall +answer "@${adresse}" "$zone" "$type" 2>&1)
        if [[ $? -ne 0 ]] || grep -q 'timed out\|no servers could be reached' <<< "$reponse"; then
            etat=$CRITICAL; problemes+=("${ns} ne répond pas (${type})"); continue 2
        fi
        signatures=$(awk -v t="$type" '$4 == "RRSIG" && $5 == t { print $9 ":" $10 }' <<< "$reponse")
        if [[ -z "$signatures" ]]; then
            if awk -v t="$type" '$4 == t { f = 1 } END { exit !f }' <<< "$reponse"; then
                etat=$CRITICAL; problemes+=("${ns} sert ${type} sans RRSIG")
            fi
            continue
        fi
        for signature in $signatures; do
            fin=${signature%%:*}
            debut=${signature#*:}
            epoch=$(vers_epoch "$fin") || continue
            epoch_debut=$(vers_epoch "$debut") || continue
            (( epoch > epoch_debut )) || continue
            part=$(( (epoch - maintenant) * 100 / (epoch - epoch_debut) ))
            if [[ -z "$part_min" ]] || (( part < part_min )); then
                part_min=$part
                echeance_min=$epoch
                duree_vie=$(( (epoch - epoch_debut) / 3600 ))
                detail_min="${type} sur ${ns}"
            fi
        done
    done
done

[[ -z "$echeance_min" ]] && { echo "UNKNOWN - DNSSEC ${zone} : aucune signature lue sur les serveurs faisant autorité"; exit $UNKNOWN; }

reste_s=$((echeance_min - maintenant))
reste_j=$(LC_ALL=C awk -v s="$reste_s" 'BEGIN { printf "%.1f", s / 86400 }')
date_fin=$(date -d "@${echeance_min}" '+%d/%m/%Y %H:%M')

if (( part_min < seuil_critical )); then
    etat=$CRITICAL; problemes+=("signature ${detail_min} à ${part_min} % de validité restante (sur ${duree_vie} h), expire dans ${reste_j} j (${date_fin})")
elif (( part_min < seuil_warning )); then
    (( etat < WARNING )) && etat=$WARNING
    problemes+=("signature ${detail_min} à ${part_min} % de validité restante (sur ${duree_vie} h), expire dans ${reste_j} j (${date_fin})")
fi

perfdata="'validee'=1;;;0;1 'validite_restante'=${part_min}%;${seuil_warning};${seuil_critical};0;100 'expiration_jours'=${reste_j}d;;;0 'serveurs'=${nb_ns};;;0"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - DNSSEC ${zone} : ${detail% / } | ${perfdata}"
    exit $etat
fi

echo "OK - DNSSEC ${zone} : chaîne validée, DS ${ds_tags//$'\n'/,} = KSK, ${nb_ns} serveur(s) signé(s), première échéance dans ${reste_j} j (${date_fin}, ${part_min} % de validité restante) | ${perfdata}"
exit $OK
