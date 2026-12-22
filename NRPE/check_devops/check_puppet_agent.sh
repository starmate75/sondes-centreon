#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_puppet_agent.sh
# Description : Contrôle l'agent Puppet d'un serveur : dernier passage trop
#               ancien, ressources en échec, agent désactivé et oublié
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_puppet_agent.sh [-w <n>] [-c <n>] [-d <n>]
#               [-f <valeur>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un agent Puppet désactivé pour une intervention (puppet agent --disable) le
# reste jusqu'à ce que quelqu'un y pense : le serveur s'écarte peu à peu de sa
# configuration de référence. La sonde lit le résumé du dernier passage, sans
# lancer Puppet ni demander de droits.
#
# Contrôles :
#   - dernier passage ≥ -w / -c secondes (défaut 1 h / 6 h)
#   - ressources ou événements en échec → CRITICAL
#   - catalogue pas obtenu au dernier passage → CRITICAL
#   - agent désactivé : sans alerte pendant -d heures (défaut 24), puis
#     WARNING, avec le motif donné
#   - résumé introuvable ou illisible → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Passage quotidien par cron :
#   ./check_puppet_agent.sh -w 93600 -c 180000
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_puppet_agent]=/usr/lib/nagios/plugins/check_puppet_agent.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

age_warning=3600
age_critical=21600
desactive=24
resume=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Âge du dernier passage avant WARNING, en secondes (défaut 3600, soit deux
      passages manqués)
  -c  Âge du dernier passage avant CRITICAL, en secondes (défaut 21600, soit 6
      h)
  -d  Agent désactivé depuis plus de d heures → WARNING (défaut 24)
  -f  Fichier last_run_summary.yaml (cherché aux emplacements habituels par
      défaut)
AIDE
}

while getopts "w:c:d:f:h" opt; do
    case $opt in
        w) age_warning="$OPTARG" ;;
        c) age_critical="$OPTARG" ;;
        d) desactive="$OPTARG" ;;
        f) resume="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age_warning age_critical desactive; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done

prefixe="Puppet"
etat=$OK
problemes=()
perfdata=""

# Mémorise un problème et élève l'état : CRITICAL l'emporte sur UNKNOWN,
# qui l'emporte sur WARNING
signaler() {
    local -a rang=(0 1 3 2)
    (( rang[$1] > rang[etat] )) && etat=$1
    problemes+=("$2")
}

# Compare une valeur à ses seuils (vide = pas de seuil) et signale le dépassement
comparer() {
    case $(LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (c != "" && v + 0 >= c + 0) ? 2 : (w != "" && v + 0 >= w + 0) ? 1 : 0 }') in
        2) signaler $CRITICAL "$4 (seuil $3)" ;;
        1) signaler $WARNING "$4 (seuil $2)" ;;
    esac
}

# Ajoute une métrique : nom, valeur, unité, seuil WARNING, seuil CRITICAL
mesure() {
    perfdata+="'$1'=$2${3:-};${4:-};${5:-};0 "
}

# Met une durée en secondes sous forme lisible
duree() {
    local s=${1%.*}
    if (( s >= 172800 )); then echo "$((s / 86400)) j"
    elif (( s >= 7200 )); then echo "$((s / 3600)) h"
    elif (( s >= 120 )); then echo "$((s / 60)) min"
    else echo "${s} s"; fi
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

if [[ -z "$resume" ]]; then
    # Puppet 7 et plus : public/ ; versions antérieures et paquets Debian ensuite
    for candidat in /opt/puppetlabs/puppet/public/last_run_summary.yaml /opt/puppetlabs/puppet/cache/state/last_run_summary.yaml \
                    /var/lib/puppet/public/last_run_summary.yaml /var/cache/puppet/public/last_run_summary.yaml \
                    /var/lib/puppet/state/last_run_summary.yaml /var/cache/puppet/state/last_run_summary.yaml; do
        [[ -e "$candidat" ]] && { resume=$candidat; break; }
    done
fi
[[ -n "$resume" && -r "$resume" ]] || { echo "UNKNOWN - ${prefixe} : ${resume:-last_run_summary.yaml} introuvable ou illisible par $(id -un)"; exit $UNKNOWN; }

# Valeur d'une clé dans une section du résumé (YAML à deux niveaux)
valeur() {
    awk -v section="$1:" -v cle="$2:" '/^[a-z]/ { dans = ($1 == section) } dans && /^ / && $1 == cle { gsub(/"/, "", $2); print $2; exit }' "$resume"
}
maintenant=$(date +%s)
dernier=$(valeur time last_run)
[[ "$dernier" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${prefixe} : date du dernier passage absente de ${resume}"; exit $UNKNOWN; }
age=$((maintenant - dernier))
total=$(valeur resources total); en_echec=$(valeur resources failed); modifiees=$(valeur resources changed); evenements=$(valeur events failure)
duree_passage=$(valeur time total)
if [[ -z "$total" ]]; then
    signaler $CRITICAL "catalogue pas obtenu au dernier passage"
elif (( ${en_echec:-0} > 0 || ${evenements:-0} > 0 )); then
    signaler $CRITICAL "${en_echec:-0} ressource(s) en échec sur ${total}"
fi

verrou=""
for candidat in /opt/puppetlabs/puppet/cache/state/agent_disabled.lock /var/lib/puppet/state/agent_disabled.lock /var/cache/puppet/state/agent_disabled.lock; do
    [[ -e "$candidat" ]] && { verrou=$candidat; break; }
done
if [[ -n "$verrou" ]]; then
    depuis=$((maintenant - $(stat -c %Y "$verrou")))
    motif=$(sed -n 's/.*"disabled_message" *: *"\([^"]*\)".*/\1/p' "$verrou" 2>/dev/null | cut -c1-100)
    texte_verrou="agent désactivé depuis $(duree "$depuis")${motif:+ (${motif})}"
    (( depuis > ${desactive%.*} * 3600 )) && signaler $WARNING "$texte_verrou"
else
    texte_verrou=""
    comparer "$age" "$age_warning" "$age_critical" "dernier passage il y a $(duree "$age")"
fi
mesure age_dernier_passage "$age" s "$age_warning" "$age_critical"
mesure ressources "${total:-0}"
mesure ressources_en_echec "${en_echec:-0}" "" "" 1
mesure ressources_modifiees "${modifiees:-0}"
mesure duree_passage "${duree_passage:-0}" s
conclure "dernier passage il y a $(duree "$age"), ${total} ressource(s) conformes, ${modifiees:-0} modifiée(s)${texte_verrou:+, ${texte_verrou}}"
