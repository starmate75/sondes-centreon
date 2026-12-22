#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_vulnerabilites.sh
# Description : Compte les vulnérabilités connues restant à corriger sur la
#               machine, par criticité, en s'appuyant sur l'outillage de la
#               distribution (debsecan, dnf updateinfo, apt security)
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_vulnerabilites.sh [-m <critiques|toutes|correctifs>]
#               [-s <suite>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="critiques"
suite=""
seuil_warning=""
seuil_critical=""
libelle="Vulnérabilités"
delai=50

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        critiques  vulnérabilités jugées critiques ou importantes (défaut)
        toutes     toutes les vulnérabilités connues non corrigées
        correctifs mises à jour de sécurité en attente d'installation
  -s  Suite Debian pour debsecan (ex: bookworm), sinon détectée
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 120)

Utilise debsecan sur Debian/Ubuntu, dnf updateinfo sur RHEL/CentOS.
AIDE
}

while getopts "m:s:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        s) suite="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

case "$mode" in
    critiques) [[ -z "$seuil_warning" ]] && seuil_warning=1;  [[ -z "$seuil_critical" ]] && seuil_critical=5 ;;
    toutes)    [[ -z "$seuil_warning" ]] && seuil_warning=50; [[ -z "$seuil_critical" ]] && seuil_critical=200 ;;
    correctifs)[[ -z "$seuil_warning" ]] && seuil_warning=1;  [[ -z "$seuil_critical" ]] && seuil_critical=10 ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (critiques, toutes, correctifs)"; exit $UNKNOWN ;;
esac

# Correctifs de sécurité en attente : le décompte se lit sur le gestionnaire de paquets
if [[ "$mode" == "correctifs" ]]; then
    if command -v apt-get >/dev/null 2>&1; then
        sortie=$(timeout "$delai" apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null) || { echo "UNKNOWN - ${libelle} : apt-get -s upgrade a échoué"; exit $UNKNOWN; }
        nombre=$(echo "$sortie" | grep -ciE '^Inst .*(security|Security)')
        detail=$(echo "$sortie" | grep -iE '^Inst .*(security|Security)' | awk '{print $2}' | head -8 | paste -sd' ' -)
    elif command -v dnf >/dev/null 2>&1; then
        sortie=$(timeout "$delai" dnf -C -q updateinfo list --security 2>/dev/null) || { echo "UNKNOWN - ${libelle} : dnf updateinfo a échoué (cache absent ?)"; exit $UNKNOWN; }
        nombre=$(echo "$sortie" | grep -c .)
        [[ -z "$sortie" ]] && nombre=0
        detail=$(echo "$sortie" | awk '{print $3}' | head -8 | paste -sd' ' -)
    else
        echo "UNKNOWN - ${libelle} : ni apt ni dnf trouvés"
        exit $UNKNOWN
    fi
    perfdata="'correctifs_securite'=${nombre};${seuil_warning};${seuil_critical};0"
    if [[ "$nombre" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${nombre} correctif(s) de sécurité en attente — ${detail} | ${perfdata}"; exit $CRITICAL
    elif [[ "$nombre" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${nombre} correctif(s) de sécurité en attente — ${detail} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : aucun correctif de sécurité en attente | ${perfdata}"
    exit $OK
fi

if command -v debsecan >/dev/null 2>&1; then
    arguments=(--format detail)
    [[ -n "$suite" ]] && arguments+=(--suite "$suite")
    sortie=$(timeout "$delai" debsecan "${arguments[@]}" 2>&1)
    code=$?
    if echo "$sortie" | grep -qiE 'unknown release|no such suite'; then
        echo "UNKNOWN - ${libelle} : suite inconnue de debsecan, la préciser avec -s"
        exit $UNKNOWN
    fi
    [[ $code -eq 124 ]] && { echo "UNKNOWN - ${libelle} : debsecan interrompu après ${delai}s"; exit $UNKNOWN; }
    [[ $code -ne 0 ]] && { echo "UNKNOWN - ${libelle} : debsecan a échoué ($(echo "$sortie" | tail -1 | cut -c1-120))"; exit $UNKNOWN; }

    total=$(echo "$sortie" | grep -cE '^CVE-')
    # debsecan marque « (remotely exploitable, high urgency) » les failles les plus graves
    critiques=$(echo "$sortie" | grep -ciE 'high urgency|remotely exploitable')
    exemples=$(echo "$sortie" | grep -E '^CVE-' | head -5 | awk '{print $1}' | paste -sd' ' -)
elif command -v dnf >/dev/null 2>&1; then
    sortie=$(timeout "$delai" dnf -C -q updateinfo list --security 2>/dev/null) || { echo "UNKNOWN - ${libelle} : dnf updateinfo a échoué (cache absent ?)"; exit $UNKNOWN; }
    total=$(echo "$sortie" | grep -c .)
    [[ -z "$sortie" ]] && total=0
    critiques=$(echo "$sortie" | grep -ciE 'critical|important')
    exemples=$(echo "$sortie" | awk '{print $1}' | head -5 | paste -sd' ' -)
else
    echo "UNKNOWN - ${libelle} : ni debsecan ni dnf trouvés (paquet debsecan sur Debian/Ubuntu)"
    exit $UNKNOWN
fi

if [[ "$mode" == "critiques" ]]; then
    nombre="$critiques"
    sujet="vulnérabilité(s) à criticité élevée"
    metrique="vulnerabilites_critiques"
else
    nombre="$total"
    sujet="vulnérabilité(s) connue(s)"
    metrique="vulnerabilites"
fi

perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0 'vulnerabilites_total'=${total};;;0"

if [[ "${nombre:-0}" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet} — ${exemples} | ${perfdata}"; exit $CRITICAL
elif [[ "${nombre:-0}" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet} — ${exemples} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : ${nombre} ${sujet} sur ${total} référencée(s) | ${perfdata}"
exit $OK
