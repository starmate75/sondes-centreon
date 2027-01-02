#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bastion_ssh_conteneur.sh
# Description : Contrôle la posture Docker du bastion SSH : état, isolation
#               (privilèges, capacités, réseau), ports publiés, montages et
#               fraîcheur de l'image.
# Version     : 1.2
# Modif       : 1.2 : nom du programme lu sans processus
# Usage       : ./check_bastion_ssh_conteneur.sh -H <hote> [-a <jours_image>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Le conteneur est ce qui sépare le service exposé à Internet du NAS et du
#   reste du LAN. Trois dérives le videraient de son sens sans qu'aucun service
#   ne tombe : un montage ajouté (a fortiori le socket Docker, qui équivaut à
#   root sur le NAS), un port publié supplémentaire, ou l'ajout de privilèges.
#
#   La fraîcheur de l'image compte autant : le bastion, c'est OpenSSH exposé au
#   monde. Une image figée accumule les CVE — le cron nocturne de mise à jour
#   des images doit donc rester efficace, et cette sonde le prouve.
#
#   Un compteur de redémarrages qui grimpe signe soit un plantage répété de
#   sshd, soit une exploitation en cours.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME="${0##*/}"

hote=""
utilisateur="supervision"
port_ssh=22
ports_attendus=""
montages_attendus="/volume1/docker/bastion-ssh/config:/config"
reseau_attendu="host"
age_warning=30
age_critical=90
redemarrages_max=3
timeout_ssh=15

usage() {
    echo "Usage: ${PROGNAME} -H <hote> [-u <user>] [-S <port>] [-P <ports>]"
    echo "       [-M <montages>] [-a <jours_warn>] [-A <jours_crit>]"
    echo "       [-r <redemarrages_max>] [-t <timeout>] [-h]"
    echo ""
    echo "  -H  NAS hébergeant le bastion (obligatoire)"
    echo "  -u  Utilisateur SSH du collecteur (défaut: ${utilisateur})"
    echo "  -S  Port SSH du NAS (défaut: ${port_ssh})"
    echo "  -P  Ports publiés autorisés, séparés par des virgules (défaut: aucun, mode host)"
    echo "  -N  Mode réseau attendu (défaut: ${reseau_attendu})"
    echo "  -M  Montages autorisés (préfixes source:cible), séparés par des virgules"
    echo "  -a  Âge de l'image en jours déclenchant un WARNING (défaut: ${age_warning})"
    echo "  -A  Âge de l'image en jours déclenchant un CRITICAL (défaut: ${age_critical})"
    echo "  -r  Redémarrages tolérés (défaut: ${redemarrages_max})"
    echo "  -t  Timeout SSH en secondes (défaut: ${timeout_ssh})"
    exit $UNKNOWN
}

while getopts "H:u:S:P:M:N:a:A:r:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        S) port_ssh="$OPTARG" ;;
        P) ports_attendus="$OPTARG" ;;
        M) montages_attendus="$OPTARG" ;;
        N) reseau_attendu="$OPTARG" ;;
        a) age_warning="$OPTARG" ;;
        A) age_critical="$OPTARG" ;;
        r) redemarrages_max="$OPTARG" ;;
        t) timeout_ssh="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

etat=$(ssh -o ConnectTimeout="${timeout_ssh}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -p "${port_ssh}" "${utilisateur}@${hote}" bastion-conteneur 2>/dev/null)
code_ssh=$?

if [[ ${code_ssh} -ne 0 || -z "${etat}" ]]; then
    echo "UNKNOWN - Collecteur SSH indisponible sur ${hote} (code ${code_ssh})"
    exit $UNKNOWN
fi

valeur_de() {
    printf '%s\n' "${etat}" | grep -m1 "^${1}=" | cut -d= -f2-
}

# --- État du conteneur : bloquant, on s'arrête là -----------------------------
statut=$(valeur_de etat)

if [[ -z "${statut}" ]]; then
    echo "UNKNOWN - Conteneur bastion-ssh introuvable sur ${hote}"
    exit $UNKNOWN
fi

if [[ "${statut}" != "running" ]]; then
    echo "CRITICAL - Conteneur bastion-ssh à l'état ${statut} : aucun accès distant possible | 'redemarrages'=0;;;0;"
    exit $CRITICAL
fi

anomalies=()
avertissements=()

# --- Isolation ---------------------------------------------------------------
[[ "$(valeur_de privilegie)" == "true" ]] && \
    anomalies+=("conteneur privilégié : isolation nulle vis-à-vis du NAS")

capacites=$(valeur_de capacites_ajoutees)
[[ -n "${capacites}" && "${capacites}" != "aucune" ]] && \
    anomalies+=("capacités ajoutées : ${capacites}")

options_securite=$(valeur_de options_securite)
[[ "${options_securite}" != *"no-new-privileges"* ]] && \
    anomalies+=("no-new-privileges désactivé : élévation de privilèges possible via setuid")

pid_hote=$(valeur_de pid_hote)
[[ "${pid_hote}" == "host" ]] && \
    anomalies+=("espace de processus partagé avec le NAS (pid=host)")

# Le mode réseau conditionne la visibilité de l'adresse source : en bridge, le
# proxy userland de Docker la remplace par celle de la passerelle, ce qui aveugle
# la sonde d'authentification. Un retour au bridge est donc une régression.
reseau=$(valeur_de reseau)
[[ "${reseau}" != "${reseau_attendu}" ]] && \
    anomalies+=("réseau en mode ${reseau} au lieu de ${reseau_attendu} : l'adresse source des clients est masquée")

# --- Ports publiés : tout port en plus élargit la surface exposée -------------
IFS=',' read -ra liste_ports <<< "${ports_attendus}"

while IFS= read -r publie; do
    [[ -z "${publie}" ]] && continue
    trouve="non"
    for attendu in "${liste_ports[@]}"; do
        [[ "${publie}" == "${attendu}" ]] && { trouve="oui"; break; }
    done
    [[ "${trouve}" == "non" ]] && anomalies+=("port publié non prévu : ${publie}")
done < <(printf '%s\n' "${etat}" | grep '^port_publie=' | cut -d= -f2-)

# --- Montages : le socket Docker vaut un accès root au NAS --------------------
IFS=',' read -ra liste_montages <<< "${montages_attendus}"

while IFS= read -r montage; do
    [[ -z "${montage}" ]] && continue

    if [[ "${montage}" == *"docker.sock"* ]]; then
        anomalies+=("socket Docker monté dans le bastion : équivaut à root sur le NAS")
        continue
    fi

    trouve="non"
    for attendu in "${liste_montages[@]}"; do
        [[ "${montage}" == "${attendu}"* ]] && { trouve="oui"; break; }
    done
    [[ "${trouve}" == "non" ]] && anomalies+=("montage non prévu : ${montage}")
done < <(printf '%s\n' "${etat}" | grep '^montage=' | cut -d= -f2-)

# --- Redémarrages ------------------------------------------------------------
redemarrages=$(valeur_de redemarrages)
[[ -z "${redemarrages}" ]] && redemarrages=0
[[ "${redemarrages}" -gt "${redemarrages_max}" ]] && \
    avertissements+=("${redemarrages} redémarrages : sshd plante ou est sollicité anormalement")

# --- Fraîcheur de l'image ----------------------------------------------------
image_creee=$(valeur_de image_creee)
age_jours=-1

if [[ -n "${image_creee}" ]]; then
    epoch_image=$(date -d "${image_creee}" +%s 2>/dev/null)
    [[ -n "${epoch_image}" ]] && age_jours=$(( ( $(date +%s) - epoch_image ) / 86400 ))
fi

if [[ "${age_jours}" -lt 0 ]]; then
    avertissements+=("date de création de l'image illisible")
elif [[ "${age_jours}" -ge "${age_critical}" ]]; then
    anomalies+=("image vieille de ${age_jours} jours : CVE OpenSSH non corrigées, mise à jour automatique en panne")
elif [[ "${age_jours}" -ge "${age_warning}" ]]; then
    avertissements+=("image vieille de ${age_jours} jours")
fi

version_openssh=$(valeur_de version_openssh | cut -d, -f1)
[[ -z "${version_openssh}" ]] && version_openssh="version inconnue"

# --- Verdict -----------------------------------------------------------------
nb_anomalies=${#anomalies[@]}
nb_avertissements=${#avertissements[@]}
perfdata="'anomalies'=${nb_anomalies};;1;0; 'redemarrages'=${redemarrages};${redemarrages_max};;0; 'age_image_jours'=${age_jours};${age_warning};${age_critical};0;"

if [[ ${nb_anomalies} -gt 0 ]]; then
    echo "CRITICAL - Posture du conteneur bastion dégradée (${nb_anomalies}) : $(printf '%s / ' "${anomalies[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $CRITICAL
fi

if [[ ${nb_avertissements} -gt 0 ]]; then
    echo "WARNING - Conteneur bastion à surveiller (${nb_avertissements}) : $(printf '%s / ' "${avertissements[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $WARNING
fi

echo "OK - Bastion isolé et à jour : ${version_openssh}, réseau ${reseau}, image de ${age_jours} j, ${redemarrages} redémarrage(s) | ${perfdata}"
exit $OK
