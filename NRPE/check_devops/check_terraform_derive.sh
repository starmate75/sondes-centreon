#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_terraform_derive.sh
# Description : Détecte la dérive d'une infrastructure Terraform ou OpenTofu :
#               écart entre le code, l'état enregistré et les ressources
#               réelles
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_terraform_derive.sh [-d <valeur>] [-T <valeur>]
#               [-v <valeur>] [-F <valeur>] [-G] [-a <n>] [-c <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Une modification faite à la main dans la console d'un fournisseur sera
# annulée, ou provoquera une destruction, au prochain déploiement. Un plan
# régulier la révèle tout de suite. La sonde ne modifie rien : plan sans verrou
# (-lock=false) et sans question (-input=false).
#
# Un plan dépasse souvent la minute que Centreon accorde. Dans ce cas, le
# lancer par cron avec -G et -F, sous un compte qui a les accès au fournisseur,
# et laisser la sonde lire le résultat.
#
# Contrôles :
#   - plan impossible (code, accès, état illisible) → UNKNOWN, avec l'erreur
#   - ressources à créer ou à modifier → WARNING
#   - au moins -c ressources à détruire ou à remplacer (défaut 1) → CRITICAL
#   - résultat de -F plus vieux que -a heures (défaut 26) → UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle direct d'un petit projet :
#   ./check_terraform_derive.sh -d /srv/infra/dns
#
#   Plan nocturne lancé par cron :
#   ./check_terraform_derive.sh -d /srv/infra/prod -G -F /var/lib/centreon-sondes/prod.plan
#
#   Lecture de ce plan par la sonde :
#   ./check_terraform_derive.sh -d /srv/infra/prod -F /var/lib/centreon-sondes/prod.plan
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_terraform_derive]=/usr/lib/nagios/plugins/check_terraform_derive.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

repertoire=""
binaire="terraform"
variables=""
fichier=""
generer=0
age=26
destruction=1

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoire du projet, déjà initialisé (terraform init)
  -T  Binaire à utiliser (défaut terraform ; tofu pour OpenTofu)
  -v  Fichier de variables (-var-file), relatif au répertoire
  -F  Fichier de résultat, pour les plans trop longs pour Centreon
  -G  Lancer le plan sans limite de temps et ranger le résultat dans -F (à
      mettre en cron)
  -a  Âge maximal du résultat lu dans -F, en heures (défaut 26)
  -c  Ressources à détruire avant CRITICAL (défaut 1)
AIDE
}

while getopts "d:T:v:F:Ga:c:h" opt; do
    case $opt in
        d) repertoire="$OPTARG" ;;
        T) binaire="$OPTARG" ;;
        v) variables="$OPTARG" ;;
        F) fichier="$OPTARG" ;;
        G) generer=1 ;;
        a) age="$OPTARG" ;;
        c) destruction="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in age destruction; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
command -v curl >/dev/null 2>&1 || { echo "UNKNOWN - curl introuvable"; exit $UNKNOWN; }

prefixe="Terraform"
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

[[ -z "$repertoire" ]] && { echo "UNKNOWN - Répertoire du projet manquant (-d)"; exit $UNKNOWN; }
prefixe="Terraform $(basename "$repertoire")"
[[ "$generer" == "1" && -z "$fichier" ]] && { echo "UNKNOWN - ${prefixe} : -G exige un fichier de résultat (-F)"; exit $UNKNOWN; }

# Lance le plan ; code 0 = aucun écart, 2 = écarts, autre = erreur
planifier() {
    local -a arguments=(plan -detailed-exitcode -lock=false -input=false -no-color)
    [[ -n "$variables" ]] && arguments+=("-var-file=${variables}")
    TF_IN_AUTOMATION=1 "$@" "$binaire" -chdir="$repertoire" "${arguments[@]}" 2>&1
}

if [[ "$generer" == "1" || -z "$fichier" ]]; then
    command -v "$binaire" >/dev/null 2>&1 || { echo "UNKNOWN - ${prefixe} : ${binaire} introuvable"; exit $UNKNOWN; }
    [[ -d "$repertoire" ]] || { echo "UNKNOWN - ${prefixe} : ${repertoire} introuvable ou illisible"; exit $UNKNOWN; }
fi
if [[ "$generer" == "1" ]]; then
    provisoire=$(mktemp "${fichier}.XXXXXX") || { echo "UNKNOWN - ${prefixe} : écriture impossible à côté de ${fichier}"; exit $UNKNOWN; }
    sortie=$(planifier)
    printf '%s\n%s\n' "$?" "$sortie" > "$provisoire"
    # Lu ensuite par le compte de supervision
    chmod 644 "$provisoire"
    mv -f "$provisoire" "$fichier"
    echo "OK - ${prefixe} : résultat du plan rangé dans ${fichier}"
    exit $OK
elif [[ -n "$fichier" ]]; then
    [[ -r "$fichier" ]] || { echo "UNKNOWN - ${prefixe} : ${fichier} absent ou illisible, le plan planifié (-G) a-t-il tourné ?"; exit $UNKNOWN; }
    age_fichier=$(( $(date +%s) - $(stat -c %Y "$fichier") ))
    if (( age_fichier > ${age%.*} * 3600 )); then
        echo "UNKNOWN - ${prefixe} : dernier plan vieux de $(duree "$age_fichier"), la tâche planifiée ne tourne plus"
        exit $UNKNOWN
    fi
    retour=$(head -1 "$fichier")
    sortie=$(tail -n +2 "$fichier")
else
    sortie=$(planifier timeout 50)
    retour=$?
    (( retour == 124 )) && { echo "UNKNOWN - ${prefixe} : plan interrompu après 50 s, passer par un plan planifié (-G et -F)"; exit $UNKNOWN; }
fi

if [[ "$retour" != "0" && "$retour" != "2" ]]; then
    erreur=$(grep -m1 -oE 'Error: .*' <<< "$sortie" | cut -c1-160)
    echo "UNKNOWN - ${prefixe} : plan impossible (${erreur:-code ${retour}})"
    exit $UNKNOWN
fi
# « Plan: 1 to add, 2 to change, 0 to destroy. », précédé de « 1 to import » au besoin
bilan=$(grep -m1 '^Plan: ' <<< "$sortie")
nombre_de() { local n; n=$(grep -oE "[0-9]+ to $1" <<< "$bilan" | cut -d' ' -f1); echo "${n:-0}"; }
ajouts=$(nombre_de add); changements=$(nombre_de change); destructions=$(nombre_de destroy)
ressources=$(grep -oE '^  # [^ ]+ (will|must) be' <<< "$sortie" | awk '{ print $2 }' | head -5 | paste -sd, | sed 's/,/, /g')
if (( ${destruction%.*} > 0 && destructions >= ${destruction%.*} )); then
    signaler $CRITICAL "${destructions} à détruire, ${ajouts} à créer, ${changements} à modifier (${ressources})"
elif [[ "$retour" == "2" ]]; then
    if (( ajouts + changements + destructions == 0 )); then
        signaler $WARNING "seules des valeurs de sortie ont changé"
    else
        signaler $WARNING "${ajouts} à créer, ${changements} à modifier, ${destructions} à détruire (${ressources})"
    fi
fi
mesure ressources_a_creer "$ajouts"
mesure ressources_a_modifier "$changements"
mesure ressources_a_detruire "$destructions" "" "" "$destruction"
conclure "aucun écart entre le code et l'infrastructure${age_fichier:+ (plan vieux de $(duree "$age_fichier"))}"
