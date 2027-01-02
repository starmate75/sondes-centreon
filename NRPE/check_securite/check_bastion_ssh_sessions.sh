#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bastion_ssh_sessions.sh
# Description : Surveille l'usage réel du bastion SSH : sessions ouvertes et
#               destinations des rebonds en cours. Alerte si un rebond sort de
#               la liste blanche ou si le nombre de sessions est anormal.
# Version     : 1.2
# Modif       : 1.2 : nom du programme lu sans processus
# Usage       : ./check_bastion_ssh_sessions.sh -H <hote> [-p <destinations>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Les autres sondes vérifient que le confinement est en place ; celle-ci
#   vérifie qu'il tient. Elle observe les flux réellement établis depuis le
#   conteneur : si une connexion part vers autre chose que le poste et le
#   serveur Centreon, c'est que « permitopen » a été contourné ou que le
#   conteneur exécute autre chose que sshd — le seul signal qui distingue une
#   compromission active d'une simple dérive de configuration.
#
#   Le nombre de sessions simultanées sert de second signal : un usage nomade
#   depuis un téléphone en ouvre une, exceptionnellement deux. Une dizaine
#   signale un partage de clé ou un tunnel automatisé.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

hote=""
utilisateur="supervision"
port_ssh=22
destinations_attendues="192.0.2.127:22,192.0.2.44:22"
seuil_warning=3
seuil_critical=6
timeout_ssh=15

usage() {
    echo "Usage: ${PROGNAME} -H <hote> [-u <user>] [-S <port>] [-p <destinations>]"
    echo "       [-w <warn>] [-c <crit>] [-t <timeout>] [-h]"
    echo ""
    echo "  -H  NAS hébergeant le bastion (obligatoire)"
    echo "  -u  Utilisateur SSH du collecteur (défaut: ${utilisateur})"
    echo "  -S  Port SSH du NAS (défaut: ${port_ssh})"
    echo "  -p  Destinations de rebond autorisées, séparées par des virgules"
    echo "      (défaut: ${destinations_attendues})"
    echo "  -w  WARNING au-delà de N sessions simultanées (défaut: ${seuil_warning})"
    echo "  -c  CRITICAL au-delà de N sessions simultanées (défaut: ${seuil_critical})"
    echo "  -t  Timeout SSH en secondes (défaut: ${timeout_ssh})"
    exit $UNKNOWN
}

while getopts "H:u:S:p:w:c:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        S) port_ssh="$OPTARG" ;;
        p) destinations_attendues="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        t) timeout_ssh="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

etat=$(ssh -o ConnectTimeout="${timeout_ssh}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${port_ssh}" "${utilisateur}@${hote}" bastion-sessions 2>/dev/null)
code_ssh=$?

if [[ ${code_ssh} -ne 0 || -z "${etat}" ]]; then
    echo "UNKNOWN - Collecteur SSH indisponible sur ${hote} (code ${code_ssh})"
    exit $UNKNOWN
fi

sessions=$(printf '%s\n' "${etat}" | grep -m1 '^sessions_actives=' | cut -d= -f2)
[[ -z "${sessions}" ]] && sessions=0

# --- Destinations des flux établis depuis le conteneur ------------------------
# On ne retient que les flux sortants : la destination est le champ distant du
# netstat du conteneur, hors connexions entrantes sur le port d'écoute.
IFS=',' read -ra liste_attendue <<< "${destinations_attendues}"

rebonds=0
rebonds_illicites=()
detail_rebonds=()

while IFS= read -r flux; do
    [[ -z "${flux}" ]] && continue

    distante="${flux##*>}"
    locale="${flux%%>*}"

    # Connexion entrante sur le port d'ecoute du bastion : ce n'est pas un rebond
    [[ "${locale}" == *":2222" ]] && continue

    rebonds=$(( rebonds + 1 ))
    detail_rebonds+=("${distante}")

    trouvee="non"
    for attendue in "${liste_attendue[@]}"; do
        [[ "${distante}" == "${attendue}" ]] && { trouvee="oui"; break; }
    done
    [[ "${trouvee}" == "non" ]] && rebonds_illicites+=("${distante}")
done < <(printf '%s\n' "${etat}" | grep '^flux=' | cut -d= -f2-)

nb_illicites=${#rebonds_illicites[@]}
perfdata="'sessions'=${sessions};${seuil_warning};${seuil_critical};0; 'rebonds'=${rebonds};;;0; 'rebonds_illicites'=${nb_illicites};;1;0;"

detail=""
[[ ${rebonds} -gt 0 ]] && detail=" vers $(printf '%s, ' "${detail_rebonds[@]}" | sed 's/, $//')"

# --- Verdict -----------------------------------------------------------------
if [[ ${nb_illicites} -gt 0 ]]; then
    echo "CRITICAL - Rebond hors liste blanche depuis le bastion : $(printf '%s / ' "${rebonds_illicites[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${sessions}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - ${sessions} sessions simultanées sur le bastion${detail} : usage anormal | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${sessions}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - ${sessions} sessions simultanées sur le bastion${detail} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${sessions} session(s), ${rebonds} rebond(s) conforme(s)${detail} | ${perfdata}"
exit $OK
