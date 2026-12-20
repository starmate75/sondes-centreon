#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_depot_git.sh
# Description : Signale les fichiers d'un dépôt git modifiés ou nouveaux et
#               restés hors commit depuis plus de -a heures (git status
#               --porcelain, âge = date de modification du fichier ; pour un
#               fichier supprimé, celle de son dossier). Les modifications
#               récentes sont tolérées : un travail en cours n'est pas un
#               oubli. Lecture seule ; safe.directory est levé pour l'appel,
#               le dépôt appartenant en général à un autre utilisateur que
#               celui de l'agent (nagios).
# Date        : 2026-10-07
# Version     : 1.0
# Usage       : ./check_depot_git.sh -d <dépôt> [-a <heures>] [-c <nb>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (24 h) :
#   ./check_depot_git.sh -d /mnt/nas/Technique
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_depot_git]=/usr/lib/nagios/plugins/check_depot_git.sh -d $ARG1$
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_depot_git -a $ARG1$
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") -d <dépôt> [-a <heures>] [-c <nb>]"
    echo ""
    echo "  -d  Chemin du dépôt git (obligatoire)"
    echo "  -a  Âge au-delà duquel un fichier hors commit est signalé, en heures (défaut: 24)"
    echo "  -c  Nombre de fichiers oubliés déclenchant le CRITICAL (défaut: 0 = jamais)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Rien hors commit depuis plus de -a heures"
    echo "  1 = WARNING  Au moins un fichier modifié ou nouveau oublié depuis plus de -a heures"
    echo "  2 = CRITICAL Au moins -c fichiers oubliés"
    echo "  3 = UNKNOWN  Dépôt absent ou illisible"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
depot=""
age_heures=24
seuil_critique=0

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "d:a:c:h" opt; do
    case $opt in
        d) depot="$OPTARG" ;;
        a) age_heures="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

# ── Vérifications ──────────────────────────────────────────────────────────
[[ -z "$depot" ]] && { echo "UNKNOWN - Dépôt manquant (-d)"; exit $UNKNOWN; }
[[ "$age_heures" =~ ^[0-9]+$ && "$seuil_critique" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeurs -a/-c non entières"; exit $UNKNOWN; }
etat_git=$(git -c safe.directory='*' -C "$depot" status --porcelain --untracked-files=normal 2>&1)
if [[ $? -ne 0 ]]; then
    echo "UNKNOWN - Dépôt ${depot} illisible : $(head -n1 <<< "$etat_git")"
    exit $UNKNOWN
fi

# ── Fichiers hors commit plus vieux que -a heures ──────────────────────────
limite=$(( $(date +%s) - age_heures * 3600 ))
nb_total=0
nb_oublies=0
plus_ancien=0
liste=""
while IFS= read -r ligne; do
    [[ -z "$ligne" ]] && continue
    (( nb_total++ ))
    code=${ligne:0:2}
    chemin=${ligne:3}
    chemin=${chemin##* -> }
    chemin=${chemin#\"}; chemin=${chemin%\"}
    cible="${depot%/}/${chemin%/}"
    [[ -e "$cible" ]] || cible=$(dirname "$cible")
    date_modif=$(stat -c %Y "$cible" 2>/dev/null || echo 0)
    (( date_modif > limite )) && continue
    (( nb_oublies++ ))
    age=$(( ($(date +%s) - date_modif) / 3600 ))
    (( age > plus_ancien )) && plus_ancien=$age
    case "${code// /}" in
        "??") nature="nouveau" ;;
        D*|*D) nature="supprimé" ;;
        *) nature="modifié" ;;
    esac
    (( nb_oublies <= 5 )) && liste+="${chemin} (${nature}, ${age} h) / "
done <<< "$etat_git"

perfdata="'fichiers_oublies'=${nb_oublies};1;$( (( seuil_critique > 0 )) && echo "$seuil_critique");0 'hors_commit'=${nb_total};;;0 'plus_ancien_h'=${plus_ancien};;;0"
message="${depot} : ${nb_oublies} fichier(s) hors commit depuis plus de ${age_heures} h : ${liste% / }$( (( nb_oublies > 5 )) && echo " / …")"

if (( seuil_critique > 0 && nb_oublies >= seuil_critique )); then
    echo "CRITICAL - ${message} | ${perfdata}"; exit $CRITICAL
elif (( nb_oublies > 0 )); then
    echo "WARNING - ${message} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${depot} : rien d'oublié (${nb_total} modification(s) de moins de ${age_heures} h) | ${perfdata}"
exit $OK
