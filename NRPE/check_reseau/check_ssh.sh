#!/usr/bin/env bash
# =============================================================================
# NOM         : check_ssh.sh
# DESCRIPTION : Vérifie la disponibilité et le temps de réponse d'un service SSH
# USAGE       : check_ssh.sh -H <host> [-p <port>] [-b <banner>] [-w <warn_ms>] [-c <crit_ms>] [-t <timeout>]
# AUTEUR      : Romain Joire
# SIGNATURE   : Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
# VERSION     : 1.0
# DATE        : 2026-05-18
# =============================================================================
# EXIT CODES  : 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN
# EXEMPLES    :
#   check_ssh.sh -H 10.172.120.185
#   check_ssh.sh -H 10.172.120.185 -p 2222 -w 1000 -c 3000
#   check_ssh.sh -H 10.172.120.185 -b "OpenSSH" -w 500 -c 2000
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification SSH basique :
#   ./check_ssh.sh -H 10.172.120.185
#
#   Port non standard avec vérification de bannière :
#   ./check_ssh.sh -H 10.172.120.185 -p 2222 -b "OpenSSH"
#
#   Avec seuils de temps de réponse :
#   ./check_ssh.sh -H 10.172.120.185 -w 500 -c 2000
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_ssh.sh -H $HOSTADDRESS$ -p $_SERVICESSHPORT$$ -w $_SERVICEWARNING$$ -c $_SERVICECRITICAL$$
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_ssh]=/usr/lib/nagios/plugins/check_ssh.sh -H $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_ssh -a $HOSTADDRESS$ $_SERVICESSHPORT$$ $_SERVICEWARNING$$ $_SERVICECRITICAL$$
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Note : cette sonde interroge directement l'équipement via réseau.
#   L'exécution via NRPE/CMA est possible mais rarement nécessaire.
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_ssh : /usr/lib/nagios/plugins/check_ssh.sh -H $ARG1$ -p $ARG2$ -w $ARG3$ -c $ARG4$
#   Commande Centreon :
#   check_ssh!$HOSTADDRESS$!$_SERVICESSHPORT$$!$_SERVICEWARNING$$!$_SERVICECRITICAL$$
#
# =============================================================================
# =============================================================================

# --- Constantes Nagios ---
readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# --- Valeurs par défaut ---
TIMEOUT=10
hote=""
port=22
banniere_attendue=""
seuil_warning=1000
seuil_critical=3000

# --- Gestion des options ---
usage() {
    echo "Usage: $(basename "$0") -H <host> [-p <port>] [-b <banner>] [-w <warn_ms>] [-c <crit_ms>] [-t <timeout>]"
    echo "  -H  Hôte à vérifier (obligatoire)"
    echo "  -p  Port SSH (défaut: 22)"
    echo "  -b  Chaîne attendue dans la bannière SSH"
    echo "  -w  Seuil WARNING sur le temps de réponse en ms (défaut: 1000)"
    echo "  -c  Seuil CRITICAL sur le temps de réponse en ms (défaut: 3000)"
    echo "  -t  Timeout en secondes (défaut: 10)"
    echo "  -h  Affiche cette aide"
    exit "${UNKNOWN}"
}

while getopts "H:p:b:w:c:t:h" opt; do
    case "${opt}" in
        H) hote="${OPTARG}" ;;
        p) port="${OPTARG}" ;;
        b) banniere_attendue="${OPTARG}" ;;
        w) seuil_warning="${OPTARG}" ;;
        c) seuil_critical="${OPTARG}" ;;
        t) TIMEOUT="${OPTARG}" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit "${UNKNOWN}" ;;
    esac
done

# --- Validation des paramètres ---
if [[ -z "${hote}" ]]; then
    echo "UNKNOWN - Hôte manquant (-H)"
    exit "${UNKNOWN}"
fi

if ! [[ "${port}" =~ ^[0-9]+$ ]] || [[ "${port}" -lt 1 ]] || [[ "${port}" -gt 65535 ]]; then
    echo "UNKNOWN - Port invalide : ${port}"
    exit "${UNKNOWN}"
fi

if ! [[ "${seuil_warning}" =~ ^[0-9]+$ ]] || ! [[ "${seuil_critical}" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Les seuils doivent être des entiers positifs"
    exit "${UNKNOWN}"
fi

if [[ "${seuil_warning}" -ge "${seuil_critical}" ]]; then
    echo "UNKNOWN - Le seuil WARNING (${seuil_warning}ms) doit être inférieur au seuil CRITICAL (${seuil_critical}ms)"
    exit "${UNKNOWN}"
fi

# --- Vérification de la disponibilité de nc ---
if ! command -v nc &>/dev/null; then
    echo "UNKNOWN - Commande 'nc' (netcat) introuvable — installer netcat-openbsd"
    exit "${UNKNOWN}"
fi

# --- Mesure du temps de réponse et récupération de la bannière SSH ---
# On utilise nc pour se connecter et lire la bannière SSH
# Le serveur SSH envoie sa bannière à la connexion avant toute authentification

temps_debut=$(date +%s%N 2>/dev/null)
# Fallback si %N non supporté
if [[ -z "${temps_debut}" ]] || [[ "${temps_debut}" == "N" ]]; then
    temps_debut=$(( $(date +%s) * 1000 ))
    unite="ms_approx"
else
    unite="ns"
fi

# Connexion TCP avec timeout, lecture de la première ligne (bannière SSH)
banniere_recue=$(echo "" | timeout "${TIMEOUT}" nc -w "${TIMEOUT}" "${hote}" "${port}" 2>/dev/null | head -1 | tr -d '\r\n')
code_nc=$?

temps_fin=$(date +%s%N 2>/dev/null)

# --- Calcul du temps de réponse en ms ---
if [[ "${unite}" == "ns" ]] && [[ -n "${temps_fin}" ]] && [[ "${temps_fin}" != "N" ]]; then
    temps_ms=$(( (temps_fin - temps_debut) / 1000000 ))
else
    temps_fin_s=$(date +%s)
    temps_ms=$(( (temps_fin_s - (temps_debut / 1000)) ))
fi

# --- Vérification de la connexion ---
if [[ "${code_nc}" -eq 124 ]]; then
    echo "CRITICAL - Timeout dépassé (${TIMEOUT}s) — SSH ${hote}:${port} ne répond pas | 'response_ms'=${seuil_critical};${seuil_warning};${seuil_critical}"
    exit "${CRITICAL}"
fi

if [[ -z "${banniere_recue}" ]]; then
    echo "CRITICAL - Aucune bannière reçue — SSH ${hote}:${port} inaccessible | 'response_ms'=${seuil_critical};${seuil_warning};${seuil_critical}"
    exit "${CRITICAL}"
fi

# --- Vérification que c'est bien une bannière SSH ---
if ! echo "${banniere_recue}" | grep -qi '^SSH-'; then
    echo "CRITICAL - Réponse reçue mais ce n'est pas une bannière SSH sur ${hote}:${port} — Reçu: ${banniere_recue:0:50} | 'response_ms'=${temps_ms};${seuil_warning};${seuil_critical}"
    exit "${CRITICAL}"
fi

# --- Perfdata ---
perfdata="'response_ms'=${temps_ms};${seuil_warning};${seuil_critical};0;"

# --- Vérification de la bannière attendue ---
if [[ -n "${banniere_attendue}" ]]; then
    if ! echo "${banniere_recue}" | grep -qi "${banniere_attendue}"; then
        echo "WARNING - Bannière SSH inattendue sur ${hote}:${port} — Attendu: '${banniere_attendue}', Reçu: '${banniere_recue}', Temps: ${temps_ms}ms | ${perfdata}"
        exit "${WARNING}"
    fi
fi

# --- Évaluation des seuils de temps de réponse ---
if [[ "${temps_ms}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - SSH lent sur ${hote}:${port} — Temps: ${temps_ms}ms (>= ${seuil_critical}ms), Bannière: ${banniere_recue} | ${perfdata}"
    exit "${CRITICAL}"
elif [[ "${temps_ms}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - SSH lent sur ${hote}:${port} — Temps: ${temps_ms}ms (>= ${seuil_warning}ms), Bannière: ${banniere_recue} | ${perfdata}"
    exit "${WARNING}"
else
    echo "OK - SSH opérationnel sur ${hote}:${port} — Temps: ${temps_ms}ms, Bannière: ${banniere_recue} | ${perfdata}"
    exit "${OK}"
fi
