#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_maj_auto.sh
# Description : Vérifie que la mise à jour automatique d'un poste
#               (update-system.service du postinstall) passe bien : dernier
#               passage réussi depuis moins de -w / -c jours, dernier passage
#               non en échec. Source : fichier témoin (-f, heure de fin écrite
#               par update-system.sh) s'il existe, sinon l'état systemd du
#               service (lisible sans droits), qui ne distingue pas un passage
#               où la mise à jour a été reportée (batterie faible) d'un passage
#               complet. Juste après un démarrage, le minuteur peut attendre
#               jusqu'à une heure : pas d'alerte de retard pendant -g minutes.
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_maj_auto.sh [-u <unité>] [-f <témoin>] [-w <jours>] [-c <jours>] [-g <minutes>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification avec seuils par défaut (3 j / 7 j) :
#   ./check_maj_auto.sh
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans /etc/centreon-monitoring-agent/custom_checks.cfg :
#   check_maj_auto = /usr/lib/nagios/plugins/check_maj_auto.sh
#   Service Centreon : commande OS-Linux-Centreon-Monitoring-Agent-Custom-Script,
#   macro CUSTOMCHECK = check_maj_auto
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

afficher_aide() {
    echo "Usage : $(basename "$0") [-u <unité>] [-f <témoin>] [-w <jours>] [-c <jours>] [-g <minutes>]"
    echo ""
    echo "  -u  Unité systemd de la mise à jour (défaut: update-system.service)"
    echo "  -f  Fichier témoin contenant l'heure de fin (epoch) du dernier passage complet"
    echo "      (défaut: /var/lib/update-system/derniere_maj, utilisé s'il existe)"
    echo "  -w  Jours sans mise à jour réussie déclenchant le WARNING (défaut: 3)"
    echo "  -c  Idem pour le CRITICAL (défaut: 7)"
    echo "  -g  Délai de grâce après démarrage du poste, en minutes (défaut: 90)"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Mise à jour réussie depuis moins de -w jours (ou poste tout juste démarré)"
    echo "  1 = WARNING  Dernier passage en échec, ou pas de mise à jour réussie depuis -w jours"
    echo "  2 = CRITICAL Pas de mise à jour réussie depuis -c jours"
    echo "  3 = UNKNOWN  Unité absente, aucune trace de passage"
    exit $OK
}

# ── Valeurs par défaut ─────────────────────────────────────────────────────
unite="update-system.service"
temoin="/var/lib/update-system/derniere_maj"
seuil_warning=3
seuil_critique=7
grace=90

# ── Parsing des arguments ──────────────────────────────────────────────────
while getopts "u:f:w:c:g:h" opt; do
    case $opt in
        u) unite="$OPTARG" ;;
        f) temoin="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critique="$OPTARG" ;;
        g) grace="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $UNKNOWN ;;
    esac
done

for valeur in "$seuil_warning" "$seuil_critique" "$grace"; do
    [[ "$valeur" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - Valeur non entière : ${valeur}"; exit $UNKNOWN; }
done

# ── État systemd de l'unité ────────────────────────────────────────────────
IFS=$'\n' read -r -d '' etat_charge resultat fin_texte <<< "$(timeout 10 systemctl show "$unite" -p LoadState --value; timeout 10 systemctl show "$unite" -p Result --value; timeout 10 systemctl show "$unite" -p ExecMainExitTimestamp --value)"
if [[ "$etat_charge" != "loaded" ]]; then
    echo "UNKNOWN - Unité ${unite} absente de ce poste (${etat_charge:-?})"
    exit $UNKNOWN
fi

# ── Dernier passage réussi : témoin si présent, sinon systemd ──────────────
source_info="systemd"
derniere=0
if [[ -r "$temoin" ]] && [[ "$(head -c 20 "$temoin")" =~ ^[0-9]+ ]]; then
    derniere=$(grep -oE '^[0-9]+' "$temoin" | head -1)
    source_info="témoin"
elif [[ -n "$fin_texte" && "$fin_texte" != "n/a" && "$resultat" == "success" ]]; then
    derniere=$(date -d "$fin_texte" +%s 2>/dev/null || echo 0)
fi

maintenant=$(date +%s)
demarrage=$(( maintenant - $(cut -d. -f1 /proc/uptime) ))
perfdata_age=0
(( derniere > 0 )) && perfdata_age=$(( (maintenant - derniere) / 86400 ))
perfdata="'jours_depuis_maj'=${perfdata_age};${seuil_warning};${seuil_critique};0"

if [[ "$resultat" != "success" && -n "$resultat" ]]; then
    echo "WARNING - Dernier passage de ${unite} en échec (${resultat}, $(date -d "${fin_texte:-@0}" '+%d/%m %H:%M' 2>/dev/null)) | ${perfdata}"
    exit $WARNING
fi

if (( derniere == 0 )); then
    if (( maintenant - demarrage < grace * 60 )); then
        echo "OK - Poste démarré il y a $(( (maintenant - demarrage) / 60 )) min, première mise à jour attendue | ${perfdata}"
        exit $OK
    fi
    echo "UNKNOWN - Aucune trace de passage de ${unite} depuis le démarrage, sans fichier témoin | ${perfdata}"
    exit $UNKNOWN
fi

jours=$(( (maintenant - derniere) / 86400 ))
message="Dernière mise à jour réussie le $(date -d "@${derniere}" '+%d/%m/%Y %H:%M') (il y a ${jours} j, source ${source_info})"
# Sur un portable, un passage reporté faute de batterie suffisante sort aussi en succès
compgen -G "/sys/class/power_supply/BAT*" >/dev/null && [[ "$source_info" == "systemd" ]] \
    && message+=" — un passage reporté sur batterie compte comme réussi"

# Poste tout juste démarré : le minuteur Persistent rattrape le passage manqué
if (( jours >= seuil_warning && maintenant - demarrage < grace * 60 )); then
    echo "OK - ${message}, poste démarré il y a $(( (maintenant - demarrage) / 60 )) min : rattrapage attendu | ${perfdata}"
    exit $OK
fi
if (( jours >= seuil_critique )); then
    echo "CRITICAL - ${message} | ${perfdata}"; exit $CRITICAL
elif (( jours >= seuil_warning )); then
    echo "WARNING - ${message} | ${perfdata}"; exit $WARNING
fi
echo "OK - ${message} | ${perfdata}"
exit $OK
