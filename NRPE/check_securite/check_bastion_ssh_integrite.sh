#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bastion_ssh_integrite.sh
# Description : Vérifie que rien n'a dérivé dans ce qui protège le bastion SSH :
#               clés autorisées et leurs options de restriction, destinations de
#               rebond autorisées, directives sshd durcies, empreintes et droits
#               des clés d'hôte.
# Version     : 1.2
# Modif       : 1.2 : nom du programme lu sans processus
# Usage       : ./check_bastion_ssh_integrite.sh -H <hote> [-p <permitopen>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Le confinement du bastion ne tient pas à sa configuration sshd mais à la
#   ligne d'authorized_keys : « command="/bin/false" » interdit le shell et
#   « permitopen » limite les rebonds à deux destinations. Sans ces options, une
#   clé volée donne un shell et un accès à tout le LAN. La sonde vérifie donc
#   ces options une par une, pas un simple condensat.
#
#   Le risque n'est pas théorique : l'image LinuxServer régénère son sshd_config
#   à chaque mise à jour, et le cron de mise à jour des images tourne toutes les
#   nuits — une régression peut donc survenir sans aucune intervention humaine.
#
#   Les empreintes des clés d'hôte sont également remontées : leur changement
#   signe la recréation du conteneur ou une tentative d'interception. Passer
#   l'empreinte attendue avec -e transforme ce contrôle en alarme.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

hote=""
utilisateur="supervision"
port_ssh=22
permitopen_attendus="192.0.2.127:22,192.0.2.44:22"
nb_cles_max=1
maxauthtries_max=3
empreinte_attendue=""
timeout_ssh=15

usage() {
    echo "Usage: ${PROGNAME} -H <hote> [-u <user>] [-S <port>] [-p <permitopen>]"
    echo "       [-k <nb_cles_max>] [-e <empreinte_ed25519>] [-t <timeout>] [-h]"
    echo ""
    echo "  -H  NAS hébergeant le bastion (obligatoire)"
    echo "  -u  Utilisateur SSH du collecteur (défaut: ${utilisateur})"
    echo "  -S  Port SSH du NAS (défaut: ${port_ssh})"
    echo "  -p  Destinations de rebond autorisées, séparées par des virgules"
    echo "      (défaut: ${permitopen_attendus})"
    echo "  -k  Nombre maximal de clés autorisées (défaut: ${nb_cles_max})"
    echo "  -e  Empreinte SHA256 attendue de la clé d'hôte ED25519 (optionnel)"
    echo "  -t  Timeout SSH en secondes (défaut: ${timeout_ssh})"
    exit $UNKNOWN
}

while getopts "H:u:S:p:k:e:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        S) port_ssh="$OPTARG" ;;
        p) permitopen_attendus="$OPTARG" ;;
        k) nb_cles_max="$OPTARG" ;;
        e) empreinte_attendue="$OPTARG" ;;
        t) timeout_ssh="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

etat=$(ssh -o ConnectTimeout="${timeout_ssh}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${port_ssh}" "${utilisateur}@${hote}" bastion-integrite 2>/dev/null)
code_ssh=$?

if [[ ${code_ssh} -ne 0 || -z "${etat}" ]]; then
    echo "UNKNOWN - Collecteur SSH indisponible sur ${hote} (code ${code_ssh})"
    exit $UNKNOWN
fi

# Extrait la valeur d'une clef remontee par le collecteur
valeur_de() {
    printf '%s\n' "${etat}" | grep -m1 "^${1}=" | cut -d= -f2-
}

anomalies=()
avertissements=()

# --- Nombre de clés autorisées -----------------------------------------------
nb_cles=$(valeur_de nb_cles)
[[ -z "${nb_cles}" ]] && nb_cles=0

if [[ "${nb_cles}" -eq 0 ]]; then
    echo "CRITICAL - Aucune clé autorisée sur le bastion : fichier vide, illisible ou supprimé"
    exit $CRITICAL
fi

if [[ "${nb_cles}" -gt "${nb_cles_max}" ]]; then
    anomalies+=("${nb_cles} clés autorisées au lieu de ${nb_cles_max} — clé ajoutée")
fi

# --- Options de restriction de chaque clé ------------------------------------
# Chaque clé doit interdire le shell, tout désactiver par défaut, et ne rouvrir
# que le forwarding vers les destinations attendues.
IFS=',' read -ra liste_attendue <<< "${permitopen_attendus}"

while IFS= read -r options; do
    [[ -z "${options}" ]] && continue

    if [[ "${options}" == "AUCUNE" ]]; then
        anomalies+=("une clé est sans aucune restriction : shell complet sur le bastion")
        continue
    fi

    [[ "${options}" != *'command="/bin/false"'* ]] && \
        anomalies+=("clé sans command=\"/bin/false\" : exécution de commandes possible")

    [[ "${options}" != *"restrict"* ]] && \
        anomalies+=("clé sans l'option restrict : pty, agent et X11 réactivés")

    if [[ "${options}" != *"permitopen="* ]]; then
        anomalies+=("clé sans permitopen : rebond possible vers tout le LAN")
    else
        # Toute destination hors liste blanche est un elargissement du perimetre
        while IFS= read -r cible; do
            trouvee="non"
            for attendue in "${liste_attendue[@]}"; do
                [[ "${cible}" == "${attendue}" ]] && { trouvee="oui"; break; }
            done
            [[ "${trouvee}" == "non" ]] && \
                anomalies+=("destination de rebond non prévue : ${cible}")
        done < <(printf '%s\n' "${options}" | grep -o 'permitopen="[^"]*"' | cut -d'"' -f2)
    fi
done < <(printf '%s\n' "${etat}" | grep '^options_cle=' | cut -d= -f2-)

# --- Directives sshd durcies -------------------------------------------------
# Valeur attendue pour chaque directive qui ouvre une porte si elle change.
declare -A attendu=(
    [passwordauthentication]="no"
    [permitrootlogin]="no"
    [permitemptypasswords]="no"
    [kbdinteractiveauthentication]="no"
    [pubkeyauthentication]="yes"
    [allowagentforwarding]="no"
    [allowstreamlocalforwarding]="no"
    [gatewayports]="no"
    [permittunnel]="no"
    [x11forwarding]="no"
    [permituserrc]="no"
)

for directive in "${!attendu[@]}"; do
    lue=$(valeur_de "sshd_${directive}")
    if [[ -z "${lue}" ]]; then
        avertissements+=("${directive} absente de sshd_config (valeur par défaut appliquée)")
    elif [[ "${lue}" != "${attendu[${directive}]}" ]]; then
        anomalies+=("${directive}=${lue} au lieu de ${attendu[${directive}]}")
    fi
done

# AllowUsers restreint le compte utilisable : son absence ouvre tous les comptes
allowusers=$(valeur_de sshd_allowusers)
[[ -z "${allowusers}" ]] && anomalies+=("AllowUsers absente : tout compte du conteneur devient utilisable")

# AllowTcpForwarding doit rester actif, sinon le rebond ne fonctionne plus
tcpfwd=$(valeur_de sshd_allowtcpforwarding)
[[ "${tcpfwd}" == "no" ]] && avertissements+=("AllowTcpForwarding=no : les rebonds ProxyJump ne fonctionnent plus")

maxauth=$(valeur_de sshd_maxauthtries)
if [[ -n "${maxauth}" && "${maxauth}" -gt "${maxauthtries_max}" ]]; then
    avertissements+=("MaxAuthTries=${maxauth} (attendu ≤ ${maxauthtries_max})")
fi

# --- Droits des clés privées d'hôte ------------------------------------------
while IFS= read -r droits; do
    [[ -z "${droits}" ]] && continue
    [[ "${droits}" != "600" && "${droits}" != "400" ]] && \
        anomalies+=("clé privée d'hôte en ${droits} : sshd refusera de démarrer")
done < <(printf '%s\n' "${etat}" | grep '^droits_cle_hote=' | cut -d= -f2)

# --- Empreinte de la clé d'hôte ED25519 --------------------------------------
empreinte_ed25519=$(printf '%s\n' "${etat}" | grep '^cle_hote=ED25519|' | cut -d'|' -f2)

if [[ -n "${empreinte_attendue}" ]]; then
    if [[ -z "${empreinte_ed25519}" ]]; then
        anomalies+=("clé d'hôte ED25519 introuvable")
    elif [[ "${empreinte_ed25519}" != "${empreinte_attendue}" ]]; then
        anomalies+=("clé d'hôte ED25519 changée : ${empreinte_ed25519} (attendue ${empreinte_attendue})")
    fi
fi

# --- Verdict -----------------------------------------------------------------
nb_anomalies=${#anomalies[@]}
nb_avertissements=${#avertissements[@]}
perfdata="'anomalies'=${nb_anomalies};;1;0; 'avertissements'=${nb_avertissements};1;;0; 'cles_autorisees'=${nb_cles};;${nb_cles_max};0;"

if [[ ${nb_anomalies} -gt 0 ]]; then
    echo "CRITICAL - Intégrité du bastion compromise (${nb_anomalies}) : $(printf '%s / ' "${anomalies[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $CRITICAL
fi

if [[ ${nb_avertissements} -gt 0 ]]; then
    echo "WARNING - Configuration du bastion à revoir (${nb_avertissements}) : $(printf '%s / ' "${avertissements[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $WARNING
fi

echo "OK - Bastion conforme : ${nb_cles} clé(s) restreinte(s), rebonds limités à ${permitopen_attendus}, sshd durci | ${perfdata}"
exit $OK
