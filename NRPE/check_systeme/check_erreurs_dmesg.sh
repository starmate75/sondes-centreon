#!/usr/bin/env bash
# =============================================================================
# NOM         : check_erreurs_dmesg.sh
# DESCRIPTION : Détecte les nouvelles erreurs kernel dans dmesg depuis la dernière vérification
# USAGE       : check_erreurs_dmesg.sh [-k <pattern_ignore>] [-m <heures>] [-w <nb_err>] [-c <nb_err>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.1
# DATE        : 2026-12-22
# =============================================================================
# INITIALISATION :
#   Option -i : réinitialise le cache (efface les erreurs déjà vues)
#   Premier lancement : crée le cache et sort OK
#
#   Pour initialiser manuellement :
#     mkdir -p /var/cache/centreon
#     rm -f /var/cache/centreon/dmesg.cache
#     ./check_erreurs_dmesg.sh  # premier lancement créera le cache
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Initialiser le cache (premier lancement) :
#   ./check_erreurs_dmesg.sh -i
#
#   Vérification normale :
#   ./check_erreurs_dmesg.sh
#
#   Avec seuils et patterns à ignorer :
#   ./check_erreurs_dmesg.sh -w 1 -c 10 -k "ata,acpi"
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_erreurs_dmesg.sh -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_erreurs_dmesg]=/usr/lib/nagios/plugins/check_erreurs_dmesg.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_erreurs_dmesg -a $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_erreurs_dmesg : /usr/lib/nagios/plugins/check_erreurs_dmesg.sh -w $ARG1$ -c $ARG2$
#   Commande Centreon :
#   check_erreurs_dmesg!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# CONFIGURATION SUDO (requis si /var/cache/centreon n'appartient pas à l'utilisateur) :
#
#   Ajouter dans /etc/sudoers.d/monitoring-plugins-custom :
#   %monitoring ALL=(root) NOPASSWD: /bin/mkdir -p /var/cache/centreon
#   %monitoring ALL=(root) NOPASSWD: /bin/chown * /var/cache/centreon
#
#   Requis quand kernel.dmesg_restrict = 1 (défaut Debian et Ubuntu), sinon UNKNOWN :
#   %monitoring ALL=(root) NOPASSWD: /usr/bin/dmesg --level\=err\,crit\,alert\,emerg
#
#   sudo chmod 440 /etc/sudoers.d/monitoring-plugins-custom
# =============================================================================

# Codes de retour Nagios
OK=0
WARNING=1
CRITICAL=2
UNKNOWN=3

# Valeurs par défaut
TIMEOUT=30
WARN_ERREURS=1
CRIT_ERREURS=5
PATTERNS_IGNORE=""
HEURES=24
REINIT=0
CACHE_DIR="/var/cache/centreon"
CACHE_FILE="${CACHE_DIR}/dmesg.cache"

# Affiche l'aide
usage() {
    echo "Usage: $(basename "$0") [-k <pattern_ignore>] [-m <heures>] [-w <nb_err>] [-c <nb_err>] [-t <timeout>] [-i]"
    echo "  -k  Patterns à ignorer (faux positifs, séparés par virgule)"
    echo "  -m  Durée en heures pendant laquelle une nouvelle erreur reste signalée (défaut: ${HEURES})"
    echo "  -w  Seuil WARNING nombre de nouvelles erreurs (défaut: ${WARN_ERREURS})"
    echo "  -c  Seuil CRITICAL nombre de nouvelles erreurs (défaut: ${CRIT_ERREURS})"
    echo "  -t  Timeout en secondes (défaut: ${TIMEOUT})"
    echo "  -i  Réinitialise le cache des erreurs vues"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

# Analyse des arguments
while getopts "k:m:w:c:t:ih" opt; do
    case "${opt}" in
        k) PATTERNS_IGNORE="${OPTARG}" ;;
        m) HEURES="${OPTARG}" ;;
        w) WARN_ERREURS="${OPTARG}" ;;
        c) CRIT_ERREURS="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        i) REINIT=1 ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : ${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

if ! [[ "${HEURES}" =~ ^[0-9]+$ && "${WARN_ERREURS}" =~ ^[0-9]+$ && "${CRIT_ERREURS}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Durée (-m) et seuils (-w, -c) doivent être des entiers positifs"
    exit "${UNKNOWN}"
fi

# Vérification des droits sur le répertoire de cache
if [[ ! -d "${CACHE_DIR}" ]]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || \
    sudo mkdir -p "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Impossible de créer ${CACHE_DIR} (même avec sudo)"
        exit "${UNKNOWN}"
    }
    sudo chown "$(whoami):$(whoami)" "${CACHE_DIR}" 2>/dev/null || true
fi

if [[ ! -w "${CACHE_DIR}" ]]; then
    sudo chown "$(whoami):$(whoami)" "${CACHE_DIR}" 2>/dev/null || {
        echo "UNKNOWN - Répertoire ${CACHE_DIR} non accessible en écriture"
        exit "${UNKNOWN}"
    }
fi

# Réinitialisation du cache si demandé
if [[ ${REINIT} -eq 1 ]]; then
    rm -f "${CACHE_FILE}" 2>/dev/null || true
    echo "OK - Cache des erreurs dmesg réinitialisé | nouvelles_erreurs=0;${WARN_ERREURS};${CRIT_ERREURS} oom_events=0"
    exit "${OK}"
fi

# Récupérer les erreurs dmesg actuelles, par sudo si le noyau en réserve la lecture
if ! erreurs_dmesg=$(timeout "${TIMEOUT}" dmesg --level=err,crit,alert,emerg 2>/dev/null) &&
   ! erreurs_dmesg=$(timeout "${TIMEOUT}" sudo -n /usr/bin/dmesg --level=err,crit,alert,emerg 2>/dev/null); then
    echo "UNKNOWN - Lecture de dmesg refusée : droit sudo manquant (voir CONFIGURATION SUDO dans la sonde)"
    exit "${UNKNOWN}"
fi

maintenant=$(date +%s)
demarrage=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)

# Le cache garde, sous l'identifiant du démarrage, l'heure de première détection
# de chaque erreur : l'alerte tient ainsi HEURES au lieu de s'effacer au contrôle
# suivant, avant même la confirmation du moteur
ecrire_cache() {
    if ! printf '#demarrage %s\n%s' "${demarrage}" "${1:+$1$'\n'}" > "${CACHE_FILE}" 2>/dev/null; then
        echo "UNKNOWN - Écriture impossible dans ${CACHE_FILE}"
        exit "${UNKNOWN}"
    fi
}

entete=""
[[ -r "${CACHE_FILE}" ]] && read -r entete < "${CACHE_FILE}"

# Premier lancement, ou cache d'un format antérieur : mémoriser l'état actuel
if [[ "${entete}" != "#demarrage "* ]]; then
    ecrire_cache "$(sed '/^$/d; s/^/0 /' <<< "${erreurs_dmesg}")"
    nb_total=$(grep -c . <<< "${erreurs_dmesg}")
    echo "OK - Initialisation du cache dmesg (${nb_total} erreurs existantes mémorisées) | nouvelles_erreurs=0;${WARN_ERREURS};${CRIT_ERREURS} oom_events=0"
    exit "${OK}"
fi

# Après un redémarrage, les horodatages repartent de zéro : seules les erreurs au
# libellé inconnu du démarrage précédent sont nouvelles
meme_demarrage=0
[[ "${entete}" == "#demarrage ${demarrage}" ]] && meme_demarrage=1
suivi=$(awk -v maintenant="${maintenant}" -v meme="${meme_demarrage}" '
    function cle(ligne) { if (!meme) sub(/^\[[^]]*\] */, "", ligne); return ligne }
    NR == FNR { if (FNR > 1) { vu = $1; sub(/^[0-9]+ /, ""); connu[cle($0)] = vu } next }
    NF        { c = cle($0); print ((c in connu) ? connu[c] : maintenant) " " $0 }
' "${CACHE_FILE}" - <<< "${erreurs_dmesg}")
ecrire_cache "${suivi}"

nouvelles_erreurs=$(awk -v limite="$((maintenant - HEURES * 3600))" '$1 > limite { sub(/^[0-9]+ /, ""); print }' <<< "${suivi}")

# Filtrer les patterns ignorés (liste séparée par des virgules)
if [[ -n "${PATTERNS_IGNORE}" ]]; then
    nouvelles_erreurs=$(grep -viE "${PATTERNS_IGNORE//,/|}" <<< "${nouvelles_erreurs}")
fi

nb_nouvelles=$(grep -c . <<< "${nouvelles_erreurs}")
oom_events=$(grep -ciE "out of memory|oom.killer|killed process" <<< "${nouvelles_erreurs}")
dernier=$(tail -1 <<< "${nouvelles_erreurs}" | tr '|' '/' | cut -c1-80)

# Perfdata
perfdata="nouvelles_erreurs=${nb_nouvelles};${WARN_ERREURS};${CRIT_ERREURS} oom_events=${oom_events}"

# Évaluation des seuils
if [[ ${nb_nouvelles} -ge ${CRIT_ERREURS} ]]; then
    echo "CRITICAL - ${nb_nouvelles} nouvelle(s) erreur(s) kernel en ${HEURES} h dont ${oom_events} OOM. Dernière : ${dernier} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ ${nb_nouvelles} -ge ${WARN_ERREURS} ]]; then
    echo "WARNING - ${nb_nouvelles} nouvelle(s) erreur(s) kernel en ${HEURES} h. Dernière : ${dernier} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - Aucune nouvelle erreur kernel dans dmesg | ${perfdata}"
    exit "${OK}"
fi
