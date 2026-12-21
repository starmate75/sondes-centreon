#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mta_sts_dane.sh
# Description : Vérifie la cohérence des mécanismes qui imposent le TLS aux
#               serveurs de messagerie émetteurs : politique MTA-STS (TXT,
#               fichier HTTPS, mode, MX couverts, durée de cache) et
#               enregistrements DANE/TLSA validés par DNSSEC et comparés au
#               certificat réellement présenté par chaque MX en STARTTLS
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_mta_sts_dane.sh <domaine> [-m] [-D] [-a <jours>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# MTA-STS et DANE transforment le TLS opportuniste en TLS obligatoire : un
# émetteur qui applique la politique REFUSE de livrer si le MX ne correspond
# pas. Une politique en mode enforce qui ne liste plus un MX après une
# migration, un TLSA qui épingle l'ancienne clé après un renouvellement de
# certificat : le courrier entrant des grands fournisseurs (Gmail, Outlook,
# Posteo…) reste en file d'attente chez eux puis revient en erreur à
# l'expéditeur, sans aucune trace côté destinataire. C'est le renouvellement
# automatique du certificat qui casse DANE, d'où la comparaison avec le
# certificat effectivement servi.
#
# Contrôles MTA-STS (si le TXT _mta-sts est publié, ou exigé par -m) :
#   - TXT absent, sans v=STSv1 ou sans id            → CRITICAL
#   - fichier https://mta-sts.<domaine>/.well-known/mta-sts.txt
#     inaccessible, certificat invalide, mal formé   → CRITICAL
#   - MX du domaine non couvert par un motif mx:     → CRITICAL en enforce,
#                                                      WARNING en testing
#   - max_age inférieur à -a jours, si -a est fourni → WARNING
#     (Gmail publie 1 jour : un max_age court réduit la protection sans
#     rien casser, ce n'est pas une panne)
#   - mode none (politique retirée)                  → WARNING
# Contrôles DANE (si un MX publie un TLSA, ou exigé par -D) :
#   - TLSA non validé par DNSSEC (inutilisable)      → CRITICAL
#   - aucun TLSA ne correspond au certificat servi   → CRITICAL
#   - MX sans TLSA alors que d'autres en ont         → WARNING
# L'absence de TLS-RPT (_smtp._tls) est signalée sans alerte : sans lui,
# aucun émetteur ne prévient des échecs.
#
# Le port 25 sortant doit être ouvert depuis l'hôte d'exécution pour DANE.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle de ce qui est publié :
#   ./check_mta_sts_dane.sh exemple.fr
#
#   MTA-STS et DANE exigés :
#   ./check_mta_sts_dane.sh exemple.fr -m -D
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_mta_sts_dane.sh $_HOSTDOMAINE$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

domaine=""
exiger_sts=0
exiger_dane=0
max_age_min=""
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <domaine> [options]

  <domaine>  Domaine de messagerie (premier argument)
  -m  Exiger une politique MTA-STS
  -D  Exiger DANE (TLSA) sur tous les MX
  -a  max_age minimal de la politique MTA-STS en jours (défaut : non contrôlé)
  -t  Délai réseau en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    domaine=${1%.}
    shift
fi

while getopts "mDa:t:h" opt; do
    case $opt in
        m) exiger_sts=1 ;;
        D) exiger_dane=1 ;;
        a) max_age_min="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$domaine" ]] && { echo "UNKNOWN - Domaine manquant (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (le domaine doit être le premier argument)"; exit $UNKNOWN; }
for outil in dig delv curl openssl; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

options_dig=(+time=5 +tries=2)
etat=$OK
problemes=()
infos=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

# Indique si un nom de MX correspond à un motif mx: de MTA-STS
# (« *.exemple.fr » couvre exactement un niveau de sous-domaine)
mx_couvert() {
    local mx=$1 motif
    shift
    for motif in "$@"; do
        if [[ "$motif" == \*.* ]]; then
            [[ "$mx" == *".${motif#\*.}" && "${mx%.${motif#\*.}}" != *.* ]] && return 0
        else
            [[ "$mx" == "$motif" ]] && return 0
        fi
    done
    return 1
}

mx_liste=$(dig "${options_dig[@]}" +short MX "$domaine" 2>/dev/null | sort -n | awk '{ print tolower($2) }' | sed 's/\.$//' | grep .)
[[ -z "$mx_liste" ]] && { echo "UNKNOWN - ${domaine} : aucun enregistrement MX"; exit $UNKNOWN; }
nb_mx=$(wc -l <<< "$mx_liste")

# ── MTA-STS ────────────────────────────────────────────────────────────────
txt_sts=$(dig "${options_dig[@]}" +short TXT "_mta-sts.${domaine}" 2>/dev/null | tr -d '"' | grep -i 'v=STSv1')
mode_sts="absent"
if [[ -n "$txt_sts" || $exiger_sts -eq 1 ]]; then
    if [[ -z "$txt_sts" ]]; then
        signaler $CRITICAL "MTA-STS exigé mais TXT _mta-sts.${domaine} absent"
    else
        [[ "$txt_sts" =~ id=([A-Za-z0-9]+) ]] || signaler $CRITICAL "TXT _mta-sts sans id valide"
        politique=$(curl -fsS --max-time "$delai" --proto =https "https://mta-sts.${domaine}/.well-known/mta-sts.txt" 2>&1)
        code_curl=$?
        if (( code_curl != 0 )); then
            signaler $CRITICAL "politique MTA-STS inaccessible ($(cut -c1-100 <<< "${politique#curl: }"))"
        else
            politique=$(tr -d '\r' <<< "$politique")
            version=$(awk -F': *' 'tolower($1) == "version" { print $2; exit }' <<< "$politique")
            mode_sts=$(awk -F': *' 'tolower($1) == "mode" { print tolower($2); exit }' <<< "$politique")
            max_age=$(awk -F': *' 'tolower($1) == "max_age" { print $2; exit }' <<< "$politique")
            mapfile -t motifs < <(awk -F': *' 'tolower($1) == "mx" { print tolower($2) }' <<< "$politique")
            if [[ "$version" != "STSv1" || -z "$mode_sts" || ! "$max_age" =~ ^[0-9]+$ ]]; then
                signaler $CRITICAL "politique MTA-STS mal formée (version, mode ou max_age)"
            else
                case $mode_sts in
                    enforce|testing) ;;
                    none) signaler $WARNING "politique MTA-STS en mode none (retirée)" ;;
                    *) signaler $CRITICAL "mode MTA-STS inconnu : ${mode_sts}" ;;
                esac
                if [[ "$mode_sts" != "none" ]]; then
                    for mx in $mx_liste; do
                        if ! mx_couvert "$mx" "${motifs[@]}"; then
                            if [[ "$mode_sts" == "enforce" ]]; then
                                signaler $CRITICAL "MX ${mx} absent de la politique MTA-STS enforce (courrier refusé par les émetteurs)"
                            else
                                signaler $WARNING "MX ${mx} absent de la politique MTA-STS"
                            fi
                        fi
                    done
                fi
                [[ -n "$max_age_min" ]] && (( max_age < max_age_min * 86400 )) && signaler $WARNING "max_age MTA-STS de $((max_age / 86400)) j (< ${max_age_min} j)"
            fi
        fi
    fi
fi

dig "${options_dig[@]}" +short TXT "_smtp._tls.${domaine}" 2>/dev/null | grep -qi 'v=TLSRPTv1' || infos+=("pas de TLS-RPT")

# ── DANE / TLSA ────────────────────────────────────────────────────────────
nb_tlsa_ok=0
nb_mx_tlsa=0
sans_tlsa=()
for mx in $mx_liste; do
    tlsa=$(dig "${options_dig[@]}" +short TLSA "_25._tcp.${mx}" 2>/dev/null | grep -E '^[0-3] [01] [0-2] ')
    if [[ -z "$tlsa" ]]; then
        sans_tlsa+=("$mx")
        continue
    fi
    nb_mx_tlsa=$((nb_mx_tlsa + 1))

    if ! timeout $((delai * 2)) delv +nocomments "_25._tcp.${mx}" TLSA 2>&1 | grep -q 'fully validated'; then
        signaler $CRITICAL "TLSA de ${mx} non validé par DNSSEC (ignoré par les émetteurs DANE)"
        continue
    fi

    if ! timeout "$delai" bash -c "</dev/tcp/${mx}/25" 2>/dev/null; then
        signaler $CRITICAL "${mx} injoignable sur le port 25"
        continue
    fi
    chaine=$(timeout $((delai * 2)) openssl s_client -starttls smtp -connect "${mx}:25" -servername "$mx" -showcerts </dev/null 2>/dev/null)
    if ! grep -q 'BEGIN CERTIFICATE' <<< "$chaine"; then
        signaler $CRITICAL "${mx} : STARTTLS refusé ou sans certificat"
        continue
    fi

    # Découpe la chaîne présentée en certificats PEM individuels : le premier
    # est celui du serveur (usages 1 et 3), les suivants servent aux usages 0 et 2
    mapfile -t certificats < <(awk '/BEGIN CERTIFICATE/ { c = $0; next } c != "" { c = c "\\n" $0 } /END CERTIFICATE/ { print c; c = "" }' <<< "$chaine")
    correspond=0
    while read -r usage selecteur type_hash donnee; do
        donnee=$(tr -d ' ' <<< "$donnee" | tr 'A-F' 'a-f')
        if [[ "$usage" == "1" || "$usage" == "3" ]]; then
            candidats=("${certificats[0]}")
        else
            candidats=("${certificats[@]:1}")
        fi
        for pem in "${candidats[@]}"; do
            if [[ "$selecteur" == "1" ]]; then
                binaire() { printf '%b\n' "$pem" | openssl x509 -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null; }
            else
                binaire() { printf '%b\n' "$pem" | openssl x509 -outform DER 2>/dev/null; }
            fi
            case $type_hash in
                0) empreinte=$(binaire | od -An -v -tx1 | tr -d ' \n') ;;
                1) empreinte=$(binaire | openssl dgst -sha256 -r | cut -d' ' -f1) ;;
                2) empreinte=$(binaire | openssl dgst -sha512 -r | cut -d' ' -f1) ;;
            esac
            [[ -n "$empreinte" && "$empreinte" == "$donnee" ]] && { correspond=1; break 2; }
        done
    done <<< "$tlsa"

    if (( correspond == 1 )); then
        nb_tlsa_ok=$((nb_tlsa_ok + 1))
    else
        signaler $CRITICAL "${mx} : aucun TLSA ne correspond au certificat présenté (courrier refusé par les émetteurs DANE)"
    fi
done

if (( ${#sans_tlsa[@]} > 0 )); then
    if (( exiger_dane == 1 )); then
        signaler $CRITICAL "DANE exigé, MX sans TLSA : ${sans_tlsa[*]}"
    elif (( nb_mx_tlsa > 0 )); then
        signaler $WARNING "MX sans TLSA alors que d'autres en publient : ${sans_tlsa[*]}"
    fi
fi

if [[ "$mode_sts" == "absent" ]] && (( nb_mx_tlsa == 0 && exiger_sts == 0 && exiger_dane == 0 )); then
    echo "UNKNOWN - ${domaine} : ni MTA-STS ni DANE publiés, rien à vérifier (-m ou -D pour les exiger)"
    exit $UNKNOWN
fi

perfdata="'mx'=${nb_mx};;;0 'mx_dane'=${nb_tlsa_ok};;;0;${nb_mx}"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${domaine} : ${detail% / } | ${perfdata}"
    exit $etat
fi

resume="MTA-STS ${mode_sts}"
[[ "$mode_sts" != "absent" ]] && resume+=" (${nb_mx} MX couverts)"
if (( nb_mx_tlsa > 0 )); then
    resume+=", DANE conforme sur ${nb_tlsa_ok}/${nb_mx} MX"
else
    resume+=", pas de DANE"
fi
(( ${#infos[@]} > 0 )) && resume+=", ${infos[*]}"
echo "OK - ${domaine} : ${resume} | ${perfdata}"
exit $OK
