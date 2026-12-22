#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_persistance.sh
# Description : Signale tout nouveau point de démarrage automatique (service,
#               cron, module, profil, ld.so.preload) apparu depuis la référence
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_persistance.sh [-r <valeur>] [-A] [-E <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un intrus veut survivre au redémarrage. Il lui faut donc un service, une
# tâche cron, une clé, un profil de shell ou une bibliothèque préchargée : une
# quinzaine d'endroits, qui changent rarement sur un serveur. La sonde en garde
# l'empreinte et signale tout écart, y compris ceux d'une mise à jour, à
# approuver avec -A.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - /etc/ld.so.preload présent → CRITICAL, qu'il soit approuvé ou non
#   - fichier ajouté ou modifié depuis la référence → CRITICAL ; retiré →
#     WARNING
#   - aucune référence → UNKNOWN : relire l'état, puis lancer une fois avec -A
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Approuver l'état actuel :
#   ./check_persistance.sh -A
#
#   Ignorer les minuteries d'un outil de déploiement :
#   ./check_persistance.sh -E '/etc/systemd/system/deploiement-'
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_persistance]=/usr/bin/sudo /usr/lib/nagios/plugins/check_persistance.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

reference="/var/lib/centreon-sondes/persistance.ref"
approuver=0
exclusion=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -r  Fichier de référence (défaut /var/lib/centreon-sondes/persistance.ref)
  -A  Enregistrer l'état actuel comme référence, après vérification
  -E  Expression régulière des chemins à ignorer
AIDE
}

while getopts "r:AE:h" opt; do
    case $opt in
        r) reference="$OPTARG" ;;
        A) approuver=1 ;;
        E) exclusion="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
command -v sha256sum >/dev/null 2>&1 || { echo "UNKNOWN - sha256sum introuvable"; exit $UNKNOWN; }

prefixe="Persistance"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

# Sans les droits root, la lecture serait partielle et la sonde faussement verte
exiger_root() {
    [[ "$(id -u)" == "0" ]] && return
    echo "UNKNOWN - ${prefixe} : droits root exigés, exécuter par sudo (compte actuel : $(id -un))"
    exit $UNKNOWN
}

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING. Les CRITICAL passent en tête de la sortie, qui
# n'affiche que les dix premiers problèmes
signaler() {
    local -a gravites=(0 1 3 2)
    (( gravites[$1] > gravites[etat] )) && etat=$1
    if (( $1 == CRITICAL )); then
        problemes=("${problemes[@]:0:critiques_vus}" "$2" "${problemes[@]:critiques_vus}")
        critiques_vus=$((critiques_vus + 1))
    else
        problemes+=("$2")
    fi
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Affiche l'état, les problèmes (dix au plus) ou le texte nominal, et les
# métriques. Les caractères de 4 octets (emoji) sont retirés : la base Centreon
# en utf8mb3 refuserait la sortie entière
conclure() {
    local -a noms=(OK WARNING CRITICAL UNKNOWN)
    local texte="$1" total=${#problemes[@]}
    if (( total > 0 )); then
        texte=$(printf '%s / ' "${problemes[@]:0:10}")
        texte=${texte% / }
        (( total > 10 )) && texte+=" / et $((total - 10)) autre(s)"
    fi
    texte=$(tr '\n|' ' /' <<< "$texte" | LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g; s/ *$//')
    echo "${noms[$etat]} - ${prefixe} : ${texte}${perfdata:+ | ${perfdata% }}"
    exit "$etat"
}

exiger_root
releve=$(find /etc/systemd/system /usr/local/lib/systemd /run/systemd/system /etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /var/spool/cron /etc/init.d /etc/profile.d /etc/modules-load.d /etc/ld.so.conf.d /etc/udev/rules.d /etc/pam.d /etc/update-motd.d /etc/NetworkManager/dispatcher.d /etc/apt/apt.conf.d /etc/sudoers.d \( -type f -o -type l \) 2>/dev/null
    find /home /root -maxdepth 3 \( -name .bashrc -o -name .profile -o -name .bash_profile -o -name .zshrc -o -path '*/.ssh/rc' -o -path '*/.ssh/authorized_keys' \) -type f 2>/dev/null
    for f in /etc/crontab /etc/anacrontab /etc/rc.local /etc/profile /etc/bash.bashrc /etc/bashrc /etc/environment /etc/ld.so.preload; do [[ -e "$f" ]] && echo "$f"; done)
[[ -n "$exclusion" ]] && releve=$(grep -vE -- "$exclusion" <<< "$releve")
# Un lien vaut par sa cible, un fichier par son contenu et ses droits
actuel=$(sort -u <<< "$releve" | while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    if [[ -L "$f" ]]; then printf '%s\t%s\n' "lien:$(readlink "$f")" "$f"; else printf '%s:%s\t%s\n' "$(sha256sum < "$f" | cut -c1-32)" "$(stat -c '%a:%U' "$f")" "$f"; fi
done)
total=$(grep -c . <<< "$actuel")
(( total > 5 )) || { echo "UNKNOWN - ${prefixe} : relevé impossible"; exit $UNKNOWN; }
if (( approuver == 1 )); then
    mkdir -p "$(dirname "$reference")" && (umask 077; printf '%s\n' "$actuel" > "${reference}.tmp") && mv "${reference}.tmp" "$reference" || { echo "UNKNOWN - ${prefixe} : ${reference} non inscriptible"; exit $UNKNOWN; }
    echo "OK - ${prefixe} : ${total} points de démarrage enregistrés comme référence"; exit $OK
fi
[[ -s /etc/ld.so.preload ]] && signaler $CRITICAL "/etc/ld.so.preload charge $(tr -s ' \n' ',,' < /etc/ld.so.preload | sed 's/,$//' | cut -c1-80) dans tous les programmes"
if [[ ! -s "$reference" ]]; then signaler $UNKNOWN "aucune référence : vérifier l'état, puis lancer une fois avec -A"; conclure ""; fi
ecarts=$(awk -F'\t' 'NR == FNR { a[$2] = $1; next } { if (!($2 in a)) print "ajouté\t" $2; else if (a[$2] != $1) print "modifié\t" $2; delete a[$2] } END { for (f in a) print "retiré\t" f }' "$reference" - <<< "$actuel" | sort)
[[ -n "$exclusion" ]] && ecarts=$(awk -F'\t' -v e="$exclusion" '$2 !~ e' <<< "$ecarts")
compter() { grep -c "^$1" <<< "$ecarts"; }
citer() { awk -F'\t' -v g="$1" '$1 == g { print $2 }' <<< "$ecarts" | head -n 4 | paste -sd, | sed 's/,/, /g'; }
na=$(compter ajouté); nm=$(compter modifié); nr=$(compter retiré)
(( na > 0 )) && signaler $CRITICAL "${na} ajouté(s) : $(citer ajouté)"
(( nm > 0 )) && signaler $CRITICAL "${nm} modifié(s) : $(citer modifié)"
(( nr > 0 )) && signaler $WARNING "${nr} retiré(s) : $(citer retiré)"
mesure points "$total"
mesure ajoutes "$na" "" "" 1
mesure modifies "$nm" "" "" 1
mesure retires "$nr" "" 1
conclure "${total} points de démarrage, conformes à la référence du $(date -r "$reference" +%d/%m/%Y)"
