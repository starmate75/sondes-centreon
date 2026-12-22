#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_integration_ad.sh
# Description : Vérifie l'intégration d'un Linux à Active Directory (sssd,
#               realmd/adcli) : service sssd actif, domaine en ligne, relation
#               d'approbation du compte machine (adcli testjoin ou kinit sur
#               le keytab), et optionnellement la résolution d'un compte du
#               domaine
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_integration_ad.sh [-d <domaine>] [-k <keytab>]
#               [-u <compte_test>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# La panne typique ne se voit pas de l'extérieur : le mot de passe du compte
# machine a été réinitialisé côté AD (machine restaurée d'un snapshot,
# compte recréé, nettoyage des objets ordinateurs inactifs), sssd continue de
# servir son cache et les sessions ouvertes restent valides. Les nouvelles
# connexions échouent une à une, au gré de l'expiration du cache. Seul un
# kinit avec le keytab de la machine prouve que l'approbation tient encore.
#
# Contrôles, tous CRITICAL :
#   - sssd inactif ;
#   - domaine hors ligne pour sssd (sssctl domain-status) : authentification
#     sur le cache seulement ;
#   - approbation rompue : adcli testjoin, à défaut kinit -k sur le principal
#     machine (NOM$@ROYAUME) du keytab ;
#   - compte -u non résolu par NSS (getent passwd).
# Un domaine joint sans realmd (sssd configuré à la main) est pris en charge :
# le domaine est alors lu dans la section [sssd] de sssd.conf.
#
# Exécution root obligatoire (sudo) : sssctl et la lecture du keytab sont
# réservés à root.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle du domaine joint (détecté automatiquement) :
#   sudo ./check_integration_ad.sh
#
#   Avec vérification de la résolution d'un compte de service du domaine :
#   sudo ./check_integration_ad.sh -u svc_supervision
#
#   --- Intégration NRPE ---
#   command[check_integration_ad]=sudo /usr/lib/nagios/plugins/check_integration_ad.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_integration_ad
#
#   --- Intégration CMA ---
#   Commande Centreon :
#   sudo /usr/lib/nagios/plugins/check_integration_ad.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

readonly SSSD_CONF="/etc/sssd/sssd.conf"

domaine=""
keytab="/etc/krb5.keytab"
compte_test=""
libelle="Integration AD"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Domaine sssd à contrôler (défaut : premier domaine de realm list ou de sssd.conf)
  -k  Keytab de la machine (défaut /etc/krb5.keytab)
  -u  Compte du domaine dont la résolution est vérifiée (getent passwd)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum par commande en secondes (défaut 20)

Exécution root requise (sudo).
AIDE
}

while getopts "d:k:u:l:t:h" opt; do
    case $opt in
        d) domaine="$OPTARG" ;;
        k) keytab="$OPTARG" ;;
        u) compte_test="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ $EUID -ne 0 ]] && { echo "UNKNOWN - ${libelle} : exécution root requise (sudo)"; exit $UNKNOWN; }

if [[ "$(timeout 10 systemctl is-active sssd 2>/dev/null)" != "active" ]]; then
    echo "CRITICAL - ${libelle} : sssd inactif | 'sssd'=0;;;0;1 'en_ligne'=0;;;0;1 'approbation'=0;;;0;1"
    exit $CRITICAL
fi

if [[ -z "$domaine" ]] && command -v realm >/dev/null 2>&1; then
    domaine=$(timeout "$delai" realm list --name-only 2>/dev/null | head -1)
fi
if [[ -z "$domaine" && -r "$SSSD_CONF" ]]; then
    domaine=$(awk -F= '
        /^\[/ { section = $0 }
        section == "[sssd]" && $1 ~ /^[ \t]*domains[ \t]*$/ { gsub(/[ \t]/, "", $2); split($2, d, ","); print d[1]; exit }
    ' "$SSSD_CONF")
fi
[[ -z "$domaine" ]] && { echo "UNKNOWN - ${libelle} : aucun domaine joint (realm list et ${SSSD_CONF} vides), préciser -d"; exit $UNKNOWN; }

problemes=()
en_ligne=1
approbation=1

# ── Domaine en ligne pour sssd ─────────────────────────────────────────────
if command -v sssctl >/dev/null 2>&1; then
    statut=$(timeout "$delai" sssctl domain-status -o "$domaine" 2>&1)
    if grep -qi 'Online status: Online' <<< "$statut"; then
        en_ligne=1
    elif grep -qi 'Online status: Offline' <<< "$statut"; then
        en_ligne=0
        problemes+=("domaine ${domaine} hors ligne pour sssd (cache seul)")
    else
        en_ligne=0
        problemes+=("état du domaine ${domaine} illisible : $(head -1 <<< "$statut" | cut -c1-120)")
    fi
fi

# ── Relation d'approbation du compte machine ───────────────────────────────
methode=""
if command -v adcli >/dev/null 2>&1; then
    methode="adcli testjoin"
    sortie=$(timeout "$delai" adcli testjoin -D "$domaine" 2>&1)
    if [[ $? -ne 0 ]]; then
        approbation=0
        problemes+=("approbation du compte machine rompue ($(grep -m1 "^adcli:" <<< "$sortie" | sed "s/^adcli: //" | cut -c1-160))")
    fi
elif command -v kinit >/dev/null 2>&1 && command -v klist >/dev/null 2>&1; then
    methode="kinit keytab"
    [[ -r "$keytab" ]] || { echo "UNKNOWN - ${libelle} : keytab ${keytab} illisible"; exit $UNKNOWN; }
    # Le principal NOM$@ROYAUME est celui du compte ordinateur : les principaux
    # host/ et RestrictedKrbHost/ du même keytab partagent son mot de passe
    principal=$(klist -k "$keytab" 2>/dev/null | awk '$2 ~ /\$@/ { print $2; exit }')
    [[ -z "$principal" ]] && { echo "UNKNOWN - ${libelle} : aucun principal machine (NOM\$@ROYAUME) dans ${keytab}"; exit $UNKNOWN; }
    sortie=$(KRB5CCNAME="MEMORY:check_integration_ad" timeout "$delai" kinit -k -t "$keytab" "$principal" 2>&1)
    if [[ $? -ne 0 ]]; then
        approbation=0
        problemes+=("kinit ${principal} refusé ($(tail -1 <<< "$sortie" | sed 's/^kinit: //' | cut -c1-140))")
    fi
else
    echo "UNKNOWN - ${libelle} : ni adcli ni kinit/klist pour tester le compte machine"
    exit $UNKNOWN
fi

# ── Résolution d'un compte du domaine ──────────────────────────────────────
resolution=""
if [[ -n "$compte_test" ]]; then
    if timeout "$delai" getent passwd "$compte_test" >/dev/null 2>&1; then
        resolution=", compte ${compte_test} résolu"
    else
        problemes+=("compte ${compte_test} non résolu par NSS")
    fi
fi

perfdata="'sssd'=1;;;0;1 'en_ligne'=${en_ligne};;;0;1 'approbation'=${approbation};;;0;1"

if (( ${#problemes[@]} > 0 )); then
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "CRITICAL - ${libelle} (${domaine}) : ${detail% / } | ${perfdata}"
    exit $CRITICAL
fi

echo "OK - ${libelle} (${domaine}) : sssd actif, domaine en ligne, compte machine approuvé (${methode})${resolution} | ${perfdata}"
exit $OK
