#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_apt_updates_phasage.sh
# Description : Vérifie les mises à jour APT en écartant celles que le phasage
#               Ubuntu diffère, et signale celles qu'apt upgrade retient
# Date        : 2026-12-06
# Version     : 1.1
# Usage       : ./check_apt_updates_phasage.sh [-w <warning>] [-c <critical>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification manuelle :
#   ./check_apt_updates_phasage.sh
#
#   Seuils personnalisés (nombre de mises à jour applicables) :
#   ./check_apt_updates_phasage.sh -w 5 -c 20
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_apt_updates_phasage]=/usr/lib/nagios/plugins/check_apt_updates_phasage.sh -w 1 -c 100
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_apt_updates_phasage
#
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Ubuntu déploie ses mises à jour par paliers (« phased updates ») : tant que
#   la machine n'est pas comprise dans le pourcentage en cours, apt affiche le
#   paquet mais refuse de l'installer. Le paquet n'est pas en retard, il attend
#   son tour.
#
#   Le mode « pending-updates » de centreon-plugins compte ces paquets comme
#   étant en attente. Sa regex de comptage :
#
#       /\s+(\S+)\s+\(\S+\s\=\>\s(\S+)\)/
#
#   reconnaît le format « nom (ancienne => nouvelle) » sans jamais lire l'en-tête
#   du bloc qui le précède — or le bloc « deferred due to phasing » emploie
#   exactement ce format. L'alerte qui en découle est insoluble : « apt upgrade »
#   ne fait rien, et le compteur ne redescend pas.
#
#   Cette sonde ne compte que les lignes « Inst » de la simulation, seules
#   mises à jour réellement applicables, et rapporte les différées séparément.
#
#   La simulation est forcée en LC_ALL=C : l'en-tête du bloc de phasage est
#   traduit, s'appuyer sur le texte français le rendrait dépendant de la locale
#   de l'utilisateur qui exécute la sonde.
#
#   Elle force aussi APT::Get::Never-Include-Phased-Updates. Sans cette option,
#   apt applique ou non le phasage selon son contexte d'exécution : le démon
#   NRPE tourne avec PrivateTmp=yes, donc dans un espace de noms de montage
#   privé, et apt y cesse d'écarter les versions phasées. La sonde verrait alors
#   neuf mises à jour « Inst » là où le même apt, lancé dans un shell ordinaire,
#   les diffère — un résultat qui dépend de qui la lance n'est pas supervisable.
#
#   Une mise à jour qui exige de SUPPRIMER un paquet est « retenue » (kept
#   back) : apt upgrade ne supprime jamais rien, il l'écarte sans un mot
#   d'explication et la sonde 1.0, qui ne comptait que les « Inst », restait
#   OK. Cas réel du 06/12/2026 : Canonical a fait de nvidia-driver-615 un paquet
#   de transition vers 620, ce qui imposait de retirer les modules 615
#   précompilés pour chaque noyau. 21 paquets, dont des correctifs de sécurité,
#   retenus en silence depuis le 02/12 ; au noyau suivant, plus aucun module
#   NVIDIA. Seul « apt full-upgrade » débloque : une retenue est donc toujours
#   une action à mener, d'où le WARNING quel que soit le seuil -w.
#
#   apt-get range aussi dans ce bloc les paquets épinglés (apt-mark hold) :
#   ceux-là sont voulus, ils sont retirés du compte et rapportés à part.
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

readonly ENTETE_PHASAGE="The following upgrades have been deferred due to phasing:"
readonly ENTETE_RETENUS="The following packages have been kept back:"

seuil_warning=1
seuil_critical=100

# Affiche l'aide et sort en UNKNOWN
afficher_aide() {
    echo "Usage: $(basename "$0") [-w <warning>] [-c <critical>] [-h]"
    echo "  -w  Nombre de mises à jour applicables déclenchant un WARNING (défaut : 1)"
    echo "  -c  Nombre de mises à jour applicables déclenchant un CRITICAL (défaut : 100)"
    echo "  -h  Affiche cette aide"
    echo
    echo "Les mises à jour différées par le phasage Ubuntu ne déclenchent aucune"
    echo "alerte : elles sont rapportées à titre d'information. Une mise à jour"
    echo "retenue par apt upgrade (hors apt-mark hold) déclenche un WARNING."
    exit $UNKNOWN
}

# Compte les lignes d'une liste, 0 si la liste est vide
compter() {
    [[ -z "$1" ]] && { echo 0; return; }
    wc -l <<< "$1"
}

# Met une liste d'une ligne par paquet sur une seule ligne, séparée par des espaces
en_ligne() {
    tr '\n' ' ' <<< "$1" | sed 's/ $//'
}

# Extrait les noms de paquets du bloc indenté qui suit l'en-tête donné en $1.
# Le bloc s'arrête à la première ligne non indentée.
extraire_bloc() {
    awk -v entete="$1" '
        index($0, entete) == 1 { bloc = 1; next }
        bloc && /^[[:space:]]/  { print $1; next }
        bloc                    { exit }
    ' <<< "${simulation}"
}

while getopts "w:c:h" opt; do
    case $opt in
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ ! "${seuil_warning}"  =~ ^[0-9]+$ ]] && { echo "UNKNOWN - Seuil warning non numérique (-w)";  exit $UNKNOWN; }
[[ ! "${seuil_critical}" =~ ^[0-9]+$ ]] && { echo "UNKNOWN - Seuil critical non numérique (-c)"; exit $UNKNOWN; }

if ! command -v apt-get &>/dev/null; then
    echo "UNKNOWN - apt-get introuvable dans le PATH"
    exit $UNKNOWN
fi

# Le rafraîchissement des listes est assuré par apt-daily.timer. Le tenter sous
# l'utilisateur NRPE échouerait faute de droits sur /var/lib/apt/lists.
[[ "${EUID}" -eq 0 ]] && apt-get update -qq 2>/dev/null

simulation=$(LC_ALL=C apt-get upgrade -sVq -o APT::Get::Never-Include-Phased-Updates=true 2>/dev/null) || {
    echo "UNKNOWN - Échec de l'appel apt-get upgrade -sVq"
    exit $UNKNOWN
}

[[ -z "${simulation}" ]] && { echo "UNKNOWN - Simulation apt vide"; exit $UNKNOWN; }

# Seules les lignes « Inst » désignent une mise à jour qu'apt installera vraiment.
mises_a_jour=$(awk '/^Inst/ {print $2}' <<< "${simulation}")

# Le canal d'origine figure entre parenthèses sur la ligne « Inst » : c'est lui
# qui dit si la mise à jour est de sécurité, jamais le nom du paquet.
securite=$(awk '/^Inst/ && /\(.*-security/ {print $2}' <<< "${simulation}")

differees=$(extraire_bloc "${ENTETE_PHASAGE}")
bloc_retenus=$(extraire_bloc "${ENTETE_RETENUS}")

# Comparaison sans le suffixe d'architecture : apt-mark showhold et le bloc
# « kept back » ne l'écrivent pas de la même façon pour les paquets multiarch.
epingles_ref=$(apt-mark showhold 2>/dev/null | sed 's/:.*//' | sort -u)
retenus=$(awk 'NR == FNR { epingle[$1] = 1; next } { nom = $1; sub(/:.*/, "", nom) } !(nom in epingle)' \
    <(echo "${epingles_ref}") <(echo "${bloc_retenus}") | sed '/^$/d')
epingles=$(awk 'NR == FNR { epingle[$1] = 1; next } { nom = $1; sub(/:.*/, "", nom) } (nom in epingle)' \
    <(echo "${epingles_ref}") <(echo "${bloc_retenus}") | sed '/^$/d')

nb_total=$(compter "${mises_a_jour}")
nb_securite=$(compter "${securite}")
nb_differees=$(compter "${differees}")
nb_retenus=$(compter "${retenus}")
nb_epingles=$(compter "${epingles}")

perfdata="'updates'=${nb_total};${seuil_warning};${seuil_critical};0 'security'=${nb_securite};;;0 'deferred'=${nb_differees};;;0 'kept_back'=${nb_retenus};1;;0 'held'=${nb_epingles};;;0"

# Retenues, différées et épinglées complètent le message de tous les états.
mentions=""
if [[ "${nb_retenus}" -gt 0 ]]; then
    mentions+=" — ${nb_retenus} retenue(s) par apt upgrade, apt full-upgrade nécessaire : $(en_ligne "${retenus}")"
fi
if [[ "${nb_differees}" -gt 0 ]]; then
    mentions+=" — ${nb_differees} différée(s) par le phasage : $(en_ligne "${differees}")"
fi
if [[ "${nb_epingles}" -gt 0 ]]; then
    mentions+=" — ${nb_epingles} épinglée(s) (apt-mark hold) : $(en_ligne "${epingles}")"
fi

if [[ "${nb_securite}" -gt 0 ]]; then
    echo "CRITICAL - ${nb_total} mise(s) à jour applicable(s) dont ${nb_securite} de sécurité : $(en_ligne "${securite}")${mentions} | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${nb_total}" -ge "${seuil_critical}" ]]; then
    echo "CRITICAL - ${nb_total} mise(s) à jour applicable(s) (aucune de sécurité)${mentions} | ${perfdata}"
    exit $CRITICAL
fi

if [[ "${nb_total}" -ge "${seuil_warning}" ]]; then
    echo "WARNING - ${nb_total} mise(s) à jour applicable(s) (aucune de sécurité) : $(en_ligne "${mises_a_jour}")${mentions} | ${perfdata}"
    exit $WARNING
fi

if [[ "${nb_retenus}" -gt 0 ]]; then
    echo "WARNING - Aucune mise à jour applicable${mentions} | ${perfdata}"
    exit $WARNING
fi

echo "OK - Aucune mise à jour applicable${mentions} | ${perfdata}"
exit $OK
