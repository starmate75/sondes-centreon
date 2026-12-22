#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sshd_config.sh
# Description : Contrôle les réglages réellement appliqués par le serveur SSH
#               (sshd -T) : connexion de root, mot de passe, algorithmes
#               périmés
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_sshd_config.sh [-M] [-R] [-a <valeur>] [-t <n>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Relire sshd_config ne suffit plus : les fichiers de sshd_config.d passent
# avant, et cloud-init y dépose volontiers un PasswordAuthentication yes. sshd
# -T donne le résultat final, celui qui s'applique.
#
# Droits : root, donc sudo dans la commande NRPE
#
# Contrôles :
#   - configuration refusée par sshd → CRITICAL : le prochain redémarrage du
#     service coupera l'accès
#   - root accepté par mot de passe, ou mots de passe vides → CRITICAL
#   - connexion par mot de passe → WARNING, sauf avec -M ; root par clé →
#     WARNING, sauf avec -R
#   - algorithmes périmés (SHA-1, CBC, RC4, 3DES, DSA) → WARNING
#   - réglage demandé par -a non respecté → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Bastion strict :
#   ./check_sshd_config.sh -a maxauthtries=3,allowtcpforwarding=no,x11forwarding=no
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_sshd_config]=/usr/bin/sudo /usr/lib/nagios/plugins/check_sshd_config.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mdp_ok=0
root_ok=0
autorises=""
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -M  Accepter la connexion par mot de passe
  -R  Accepter la connexion de root par clé
  -a  Réglage exigé en plus, au format directive=valeur, séparés par des
      virgules (ex. x11forwarding=no)
  -t  Délai maximum par commande en secondes (défaut 30)
AIDE
}

while getopts "MRa:t:h" opt; do
    case $opt in
        M) mdp_ok=1 ;;
        R) root_ok=1 ;;
        a) autorises="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$delai" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour delai : ${delai}"; exit $UNKNOWN; }
for outil in sshd timeout; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="Configuration SSH"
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
reglages=$(timeout "$delai" sshd -T 2>&1) || {
    # Une directive Match demande un contexte de connexion
    reglages=$(timeout "$delai" sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>&1) || { signaler $CRITICAL "configuration refusée par sshd : $(tail -n 1 <<< "$reglages" | cut -c1-140)"; conclure ""; }; }
valeur() { awk -v d="$1" '$1 == d { sub(/^[^ ]+ /, ""); print; exit }' <<< "$reglages"; }
grep -q '^permitrootlogin ' <<< "$reglages" || { echo "UNKNOWN - ${prefixe} : réponse de sshd -T illisible"; exit $UNKNOWN; }
admin=$(valeur permitrootlogin); mdp=$(valeur passwordauthentication); clavier=$(valeur kbdinteractiveauthentication)
[[ "$(valeur permitemptypasswords)" == "yes" ]] && signaler $CRITICAL "mots de passe vides acceptés"
par_mdp=0; [[ "$mdp" == "yes" || ( "$clavier" == "yes" && "$(valeur usepam)" == "yes" ) ]] && par_mdp=1
if [[ "$admin" == "yes" && "$par_mdp" == "1" ]]; then signaler $CRITICAL "root accepté par mot de passe"
elif [[ "$admin" != "no" && "$admin" != "forced-commands-only" ]] && (( root_ok == 0 )); then signaler $WARNING "root accepté par clé (permitrootlogin ${admin})"; fi
(( par_mdp == 1 && mdp_ok == 0 )) && signaler $WARNING "connexion par mot de passe acceptée ($([[ "$mdp" == "yes" ]] && echo passwordauthentication || echo kbdinteractiveauthentication))"
perimes=$( { valeur ciphers | tr ',' '\n' | grep -E 'cbc|arcfour|3des'; valeur macs | tr ',' '\n' | grep -E 'md5|sha1-96'; valeur kexalgorithms | tr ',' '\n' | grep -E 'group1-|group14-sha1|group-exchange-sha1'; valeur hostkeyalgorithms | tr ',' '\n' | grep -E '^ssh-(dss|rsa)(-cert.*)?$'; } | sort -u)
np=$(grep -c . <<< "$perimes")
(( np > 0 )) && signaler $WARNING "${np} algorithme(s) périmé(s) : $(head -n 5 <<< "$perimes" | paste -sd, | sed 's/,/, /g')"
while IFS='=' read -r d v; do
    [[ -z "$d" ]] && continue
    lu=$(valeur "${d,,}"); [[ "$lu" == "$v" ]] || signaler $CRITICAL "${d,,} vaut « ${lu:-rien} » au lieu de « ${v} »"
done <<< "${autorises//,/$'\n'}"
mesure algorithmes_perimes "$np" "" 1
mesure anomalies "${#problemes[@]}" "" 1
conclure "root ${admin/no/refusé}, mots de passe $( (( par_mdp == 1 )) && echo acceptés || echo refusés), algorithmes à jour, port $(valeur port)"
