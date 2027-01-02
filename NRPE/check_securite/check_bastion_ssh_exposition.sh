#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bastion_ssh_exposition.sh
# Description : Vérifie ce qui est réellement exposé par le bastion SSH : port
#               en écoute, filtrage géographique et politique DROP du pare-feu
#               DSM (INPUT et FORWARD), et jointure effective du service depuis
#               le poller avec contrôle de l'empreinte de clé d'hôte.
# Version     : 1.2
# Modif       : 1.2 : nom du programme lu sans processus
# Usage       : ./check_bastion_ssh_exposition.sh -H <hote> [-P <port_bastion>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Ce qui protège le bastion d'Internet entier n'est pas dans le conteneur mais
#   dans le pare-feu DSM : une règle geoip qui n'autorise que la France, suivie
#   d'un DROP final. Cette règle est fragile — elle se perd à une réinitialisation
#   du pare-feu ou à une manipulation dans l'interface DSM, sans que rien ne
#   tombe : le bastion resterait joignable, mais depuis le monde entier.
#   Les deux chaînes sont contrôlées, INPUT (trafic passant par le proxy userland
#   de Docker) comme FORWARD (DNAT direct) : le chemin emprunté dépend de la
#   configuration du démon Docker et peut basculer lors d'une mise à jour DSM.
#
#   Le contrôle est doublé d'un test actif depuis le poller : le port répond-il,
#   et avec quelle clé d'hôte. Une empreinte différente de celle attendue (-f)
#   signe une interception ou un conteneur remplacé.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

hote=""
utilisateur="supervision"
port_ssh=22
port_bastion=2222
empreinte_attendue=""
timeout_ssh=15

usage() {
    echo "Usage: ${PROGNAME} -H <hote> [-u <user>] [-S <port>] [-P <port_bastion>]"
    echo "       [-f <empreinte_ed25519>] [-t <timeout>] [-h]"
    echo ""
    echo "  -H  NAS hébergeant le bastion (obligatoire)"
    echo "  -u  Utilisateur SSH du collecteur (défaut: ${utilisateur})"
    echo "  -S  Port SSH du NAS (défaut: ${port_ssh})"
    echo "  -P  Port d'écoute du bastion (défaut: ${port_bastion})"
    echo "  -f  Empreinte SHA256 attendue de la clé d'hôte ED25519 (optionnel)"
    echo "  -t  Timeout SSH en secondes (défaut: ${timeout_ssh})"
    exit $UNKNOWN
}

while getopts "H:u:S:P:f:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        S) port_ssh="$OPTARG" ;;
        P) port_bastion="$OPTARG" ;;
        f) empreinte_attendue="$OPTARG" ;;
        t) timeout_ssh="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

etat=$(ssh -o ConnectTimeout="${timeout_ssh}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${port_ssh}" "${utilisateur}@${hote}" bastion-exposition 2>/dev/null)
code_ssh=$?

if [[ ${code_ssh} -ne 0 || -z "${etat}" ]]; then
    echo "UNKNOWN - Collecteur SSH indisponible sur ${hote} (code ${code_ssh})"
    exit $UNKNOWN
fi

valeur_de() {
    printf '%s\n' "${etat}" | grep -m1 "^${1}=" | cut -d= -f2-
}

anomalies=()
avertissements=()

# --- Le service écoute-t-il ? -------------------------------------------------
en_ecoute=$(valeur_de port_en_ecoute)
[[ -z "${en_ecoute}" ]] && en_ecoute=0

if [[ "${en_ecoute}" -eq 0 ]]; then
    echo "CRITICAL - Aucune écoute sur le port ${port_bastion} du NAS : bastion injoignable | 'ecoute'=0;;;0;"
    exit $CRITICAL
fi

# --- Filtrage du pare-feu DSM ------------------------------------------------
# Le chemin réel (INPUT via proxy userland ou FORWARD via DNAT) peut basculer :
# la protection n'est acquise que si les DEUX chaînes filtrent.
chaines_protegees=0

for chaine in INPUT_FIREWALL FORWARD_FIREWALL; do
    regle=$(valeur_de "${chaine}_regle_port")
    geoip=$(valeur_de "${chaine}_geoip_fr")
    drop=$(valeur_de "${chaine}_drop_final")
    [[ -z "${regle}" ]] && regle=0
    [[ -z "${geoip}" ]] && geoip=0
    [[ -z "${drop}" ]] && drop=0

    if [[ "${drop}" -eq 0 ]]; then
        anomalies+=("${chaine} ne se termine pas par un DROP : tout est accepté par défaut")
        continue
    fi

    if [[ "${regle}" -eq 0 ]]; then
        # Sans règle d'autorisation, le DROP final ferme le port : le bastion
        # devient injoignable depuis Internet, mais rien n'est exposé.
        avertissements+=("${chaine} n'autorise plus le port ${port_bastion} : accès distant coupé")
        continue
    fi

    if [[ "${geoip}" -eq 0 ]]; then
        anomalies+=("${chaine} autorise le port ${port_bastion} sans filtrage geoip : bastion exposé au monde entier")
        continue
    fi

    chaines_protegees=$(( chaines_protegees + 1 ))
done

# --- Test actif depuis le poller ---------------------------------------------
empreinte_vue=""
scan=$(ssh-keyscan -T "${timeout_ssh}" -p "${port_bastion}" -t ed25519 "${hote}" 2>/dev/null)

if [[ -z "${scan}" ]]; then
    anomalies+=("le bastion ne répond pas sur ${hote}:${port_bastion} depuis le poller")
else
    empreinte_vue=$(printf '%s\n' "${scan}" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}')

    if [[ -n "${empreinte_attendue}" && -n "${empreinte_vue}" && "${empreinte_vue}" != "${empreinte_attendue}" ]]; then
        anomalies+=("clé d'hôte vue depuis le réseau différente de l'attendue (${empreinte_vue}) : interception ou conteneur remplacé")
    fi
fi

# --- Autres ports du NAS ouverts hors LAN : contexte pour l'opérateur ---------
nb_regles_wan=$(printf '%s\n' "${etat}" | grep -c '^regle_wan=')

# --- Verdict -----------------------------------------------------------------
nb_anomalies=${#anomalies[@]}
nb_avertissements=${#avertissements[@]}
perfdata="'anomalies'=${nb_anomalies};;1;0; 'chaines_protegees'=${chaines_protegees};;;0;2 'regles_wan'=${nb_regles_wan};;;0;"

if [[ ${nb_anomalies} -gt 0 ]]; then
    echo "CRITICAL - Exposition du bastion non maîtrisée (${nb_anomalies}) : $(printf '%s / ' "${anomalies[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $CRITICAL
fi

if [[ ${nb_avertissements} -gt 0 ]]; then
    echo "WARNING - Exposition du bastion à vérifier (${nb_avertissements}) : $(printf '%s / ' "${avertissements[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $WARNING
fi

echo "OK - Port ${port_bastion} filtré geoip FR sur les 2 chaînes, DROP final actif, service joignable | ${perfdata}"
exit $OK
