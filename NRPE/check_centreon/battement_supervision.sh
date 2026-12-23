#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : battement_supervision.sh
# Description : Publie chaque minute l'état de santé de la chaîne de
#               supervision du serveur central (moteur, broker, base,
#               fraîcheur réelle des contrôles en base, file postfix des
#               notifications) dans un fichier servi par httpd, lu de
#               l'extérieur par check_superviseur_externe.sh
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : battement_supervision.sh   (cron root, chaque minute)
# =============================================================================
# Centreon ne peut pas signaler sa propre panne : si le moteur, le broker, la
# base ou le relais mail tombe, plus aucune notification ne part, et le
# silence ressemble à une journée calme. Ce script ne notifie rien
# lui-même : il dit si la chaîne fonctionne, et c'est un autre système (un
# NAS par exemple) qui alerte, par son propre canal, quand ce fichier dit KO, vieillit
# ou disparaît. Un serveur éteint, un cron arrêté ou un httpd tombé se
# voient ainsi aussi bien qu'un moteur figé.
#
# Fichier publié (une clé par ligne) :
#   horodatage=<epoch>   date d'écriture, comparée par le lecteur à son heure
#   etat=OK|KO
#   detail=<texte>       cause(s) du KO, ou résumé
#
# MISE EN PLACE
#
#   Sur le serveur Centreon, en root (lecture de la base par la socket locale) :
#   sudo install -o root -g root -m 755 battement_supervision.sh /usr/local/sbin/
#
#   Lancement chaque minute :
#   echo '* * * * * root /usr/local/sbin/battement_supervision.sh' | sudo tee /etc/cron.d/battement-supervision
#
#   Vérification, depuis la machine qui surveillera :
#   curl http://<ip_centreon>/etat_supervision.txt
#
#   Reste à programmer check_superviseur_externe.sh sur cette autre machine :
#   sa fiche donne la suite.
#
#   À adapter en tête de script selon l'installation : FICHIER (racine web),
#   STATUS_DAT, et la liste des services si les mails ne passent pas par postfix.
# =============================================================================

set -uo pipefail
IFS=$'\n\t'

readonly FICHIER="/var/www/html/etat_supervision.txt"
readonly STATUS_DAT="/var/log/centreon-engine/status.dat"
# Fraîcheur maximale (s) du plus récent contrôle actif écrit en base par le
# broker : au-delà, le moteur tourne peut-être mais rien n'arrive en base
readonly FRAICHEUR_BDD_MAX=600
readonly STATUS_DAT_MAX=300
# File postfix : au-delà, les notifications ne partent plus (relais refusé)
readonly FILE_MAIL_MAX=5

problemes=()

# Vérifie qu'un service systemd est actif et note l'anomalie sinon
verifier_service() {
    local service="$1"
    [[ "$(systemctl is-active "$service" 2>/dev/null || true)" == "active" ]] || problemes+=("${service} inactif")
}

for service in centengine cbd mariadb postfix; do
    verifier_service "$service"
done

maintenant=$(date +%s)

if [[ -f "$STATUS_DAT" ]]; then
    age_status=$(( maintenant - $(stat -c %Y "$STATUS_DAT" 2>/dev/null || echo 0) ))
    (( age_status > STATUS_DAT_MAX )) && problemes+=("moteur figé (status.dat vieux de ${age_status} s)")
else
    problemes+=("status.dat absent")
fi

fraicheur=$(mariadb -N -B -e "SELECT UNIX_TIMESTAMP() - MAX(last_check) FROM centreon_storage.services WHERE enabled = 1 AND active_checks = 1" 2>/dev/null || true)
if [[ ! "$fraicheur" =~ ^-?[0-9]+$ ]]; then
    problemes+=("base centreon_storage illisible")
elif (( fraicheur > FRAICHEUR_BDD_MAX )); then
    problemes+=("aucun contrôle écrit en base depuis ${fraicheur} s (broker)")
fi

file_mail=$(postqueue -j 2>/dev/null | wc -l || true)
(( ${file_mail:-0} > FILE_MAIL_MAX )) && problemes+=("${file_mail} mails en file postfix (notifications bloquées)")

if (( ${#problemes[@]} > 0 )); then
    etat="KO"
    detail=$(printf '%s / ' "${problemes[@]}")
    detail="${detail% / }"
else
    etat="OK"
    detail="moteur, broker, base et relais mail opérationnels, dernier contrôle en base il y a ${fraicheur} s"
fi

temporaire=$(mktemp "${FICHIER}.XXXXXX") || exit 1
printf 'horodatage=%s\netat=%s\ndetail=%s\n' "$maintenant" "$etat" "$detail" > "$temporaire"
chmod 644 "$temporaire"
mv -f "$temporaire" "$FICHIER"
