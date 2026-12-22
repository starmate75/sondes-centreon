#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_conformite_cis.sh
# Description : Vérifie un sous-ensemble de contrôles de durcissement inspirés
#               des recommandations CIS : montages sensibles, paramètres réseau
#               du noyau, politique de mots de passe et services superflus
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_conformite_cis.sh [-m <complet|montages|reseau|mots_de_passe|services>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="complet"
seuil_warning=1
seuil_critical=5
libelle="Conformité CIS"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        complet       tous les contrôles ci-dessous (défaut)
        montages      /tmp, /var/tmp et /dev/shm montés avec nosuid et noexec
        reseau        redirections ICMP et transfert IP désactivés
        mots_de_passe longueur minimale et durée de vie configurées
        services      services d'écoute historiquement déconseillés
  -w  Seuil warning en nombre d'écarts (défaut 1)
  -c  Seuil critical (défaut 5)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Contrôles en lecture seule, sans modification du système.
AIDE
}

while getopts "m:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

ecarts=""
controles=0

# Vérifie qu'un paramètre sysctl porte la valeur attendue
verifier_sysctl() {
    local cle="$1" attendu="$2"
    controles=$((controles + 1))
    local valeur
    valeur=$(sysctl -n "$cle" 2>/dev/null)
    [[ -z "$valeur" ]] && return
    [[ "$valeur" != "$attendu" ]] && ecarts+="${cle}=${valeur} (attendu ${attendu}) / "
}

# Vérifie qu'un point de montage porte une option donnée
verifier_montage() {
    local point="$1" option="$2"
    controles=$((controles + 1))
    local ligne
    ligne=$(findmnt -no OPTIONS "$point" 2>/dev/null)
    [[ -z "$ligne" ]] && return
    echo "$ligne" | grep -qw "$option" || ecarts+="${point} sans ${option} / "
}

if [[ "$mode" == "montages" || "$mode" == "complet" ]]; then
    for point in /tmp /var/tmp /dev/shm; do
        verifier_montage "$point" nosuid
        verifier_montage "$point" nodev
    done
fi

if [[ "$mode" == "reseau" || "$mode" == "complet" ]]; then
    command -v sysctl >/dev/null 2>&1 || { echo "UNKNOWN - sysctl introuvable"; exit $UNKNOWN; }
    verifier_sysctl net.ipv4.conf.all.accept_redirects 0
    verifier_sysctl net.ipv4.conf.all.send_redirects 0
    verifier_sysctl net.ipv4.conf.all.accept_source_route 0
    verifier_sysctl net.ipv4.icmp_echo_ignore_broadcasts 1
    verifier_sysctl net.ipv4.conf.all.rp_filter 1
fi

if [[ "$mode" == "mots_de_passe" || "$mode" == "complet" ]]; then
    controles=$((controles + 2))
    if [[ -r /etc/login.defs ]]; then
        duree=$(grep -E '^\s*PASS_MAX_DAYS' /etc/login.defs 2>/dev/null | awk '{print $2}' | head -1)
        [[ -n "$duree" && "$duree" -gt 365 ]] && ecarts+="PASS_MAX_DAYS=${duree} / "
        longueur=$(grep -E '^\s*PASS_MIN_LEN' /etc/login.defs 2>/dev/null | awk '{print $2}' | head -1)
        [[ -n "$longueur" && "$longueur" -lt 8 ]] && ecarts+="PASS_MIN_LEN=${longueur} / "
    fi
    # La complexité moderne se règle dans pwquality, pas dans login.defs
    if [[ -r /etc/security/pwquality.conf ]]; then
        minlen=$(grep -E '^\s*minlen' /etc/security/pwquality.conf 2>/dev/null | cut -d= -f2 | tr -d ' ' | head -1)
        [[ -n "$minlen" && "$minlen" -lt 8 ]] && ecarts+="pwquality minlen=${minlen} / "
    fi
fi

if [[ "$mode" == "services" || "$mode" == "complet" ]]; then
    controles=$((controles + 1))
    if command -v ss >/dev/null 2>&1; then
        # Ports historiquement déconseillés : telnet, rsh, rlogin, tftp, finger
        ouverts=$(timeout "$delai" ss -lntu 2>/dev/null | awk '{print $5}' | grep -oE ':(23|512|513|514|69|79)$' | sort -u | tr -d ':' | paste -sd',' -)
        [[ -n "$ouverts" ]] && ecarts+="service(s) déconseillé(s) en écoute sur ${ouverts} / "
    fi
fi

case "$mode" in
    complet|montages|reseau|mots_de_passe|services) ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (complet, montages, reseau, mots_de_passe, services)"; exit $UNKNOWN ;;
esac

nombre=$(echo "$ecarts" | grep -o ';' | wc -l)
perfdata="'ecarts'=${nombre};${seuil_warning};${seuil_critical};0 'controles'=${controles};;;0"

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${controles} écart(s) — $(echo "${ecarts% / }" | cut -c1-160) | ${perfdata}"
    exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${controles} écart(s) — $(echo "${ecarts% / }" | cut -c1-160) | ${perfdata}"
    exit $WARNING
fi
echo "OK - ${libelle} : ${controles} contrôle(s) passés, aucun écart | ${perfdata}"
exit $OK
