#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_mtu_chemin.sh
# Description : Vérifie que des paquets de pleine taille passent jusqu'à une
#               destination, pour démasquer un tunnel ou un commutateur qui les
#               jette en silence
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_mtu_chemin.sh [-d <valeur>] [-m <n>] [-M] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Le ping répond, SSH se connecte, puis tout se fige au premier transfert : les
# petits paquets passent, les grands disparaissent, et le message «
# fragmentation nécessaire » qui devait le dire est filtré en route. C'est le
# trou noir du MTU, courant avec les tunnels, PPPoE et les trames géantes
# activées d'un seul côté.
#
# Contrôles :
#   - destination muette même aux petits paquets → UNKNOWN
#   - paquets de pleine taille perdus sans message d'erreur → CRITICAL : trou
#     noir, avec la plus grande taille qui passe
#   - taille réduite, mais annoncée par le réseau → OK, donnée dans la sortie ;
#     WARNING avec -M
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Réseau de stockage en trames géantes :
#   ./check_mtu_chemin.sh -d 192.0.2.20,192.0.2.21 -m 9000 -M
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_mtu_chemin]=/usr/lib/nagios/plugins/check_mtu_chemin.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

destinations=""
mtu=""
exiger=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Adresses à tester, séparées par des virgules (IPv4 ou IPv6)
  -m  Taille de paquet qui doit passer, en octets (défaut : MTU de l'interface
      de sortie)
  -M  Exiger cette taille ; sans cette option, une taille moindre mais annoncée
      par le réseau est acceptée
AIDE
}

while getopts "d:m:Mh" opt; do
    case $opt in
        d) destinations="$OPTARG" ;;
        m) mtu="$OPTARG" ;;
        M) exiger=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
[[ "$mtu" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour mtu : ${mtu}"; exit $UNKNOWN; }
for outil in ping ip; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="MTU"
etat=$OK
problemes=()
critiques_vus=0
perfdata=""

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

# Met une taille en octets sous forme lisible
octets() {
    LC_ALL=C awk -v o="$1" 'BEGIN { split("o Ko Mo Go To Po", u, " "); i = 1; while (o >= 1024 && i < 6) { o /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), o, u[i] }'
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

[[ -n "$destinations" ]] || { echo "UNKNOWN - Destination manquante (-d)"; exit $UNKNOWN; }
total=0; passees=0; detail=""; travail=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$journal_erreurs" "$travail"' EXIT
# Envoie trois paquets non fragmentables ; rend 0 s'il en revient un, 2 si la taille est refusée avec un message, 1 s'ils se perdent
essai() {
    local sortie
    sortie=$(LC_ALL=C ping -n -M "do" -c 3 -i 0.2 -W 1 -s "$2" "$1" 2>&1) && return 0
    grep -qiE 'frag needed|too big|message too long' <<< "$sortie" && return 2
    return 1
}
# Teste une destination et écrit « verdict taille attendue » : ok, reduit, trou, muet
sonder() {
    local cible=$1 entetes=28 visee bas haut milieu interface retour
    [[ "$cible" == *:* ]] && entetes=48
    interface=$(ip route get "$cible" 2>/dev/null | grep -oE ' dev [^ ]+' | head -n 1 | cut -d' ' -f3)
    visee=${mtu%.*}; [[ -z "$visee" ]] && visee=$(cat "/sys/class/net/${interface:-lo}/mtu" 2>/dev/null)
    [[ "$interface" == "lo" && -z "$mtu" ]] && visee=1500
    essai "$cible" 56 || { echo "muet 0 ${visee}"; return; }
    essai "$cible" $((visee - entetes)); retour=$?
    (( retour == 0 )) && { echo "ok ${visee} ${visee}"; return; }
    # Un second essai : le premier message d'erreur a pu renseigner le cache de route
    essai "$cible" $((visee - entetes)); (( $? == 2 )) && retour=2
    bas=56; haut=$((visee - entetes))
    while (( haut - bas > 8 )); do milieu=$(( (bas + haut) / 2 )); if essai "$cible" "$milieu"; then bas=$milieu; else haut=$milieu; fi; done
    if (( retour == 2 )); then echo "reduit $((bas + entetes)) ${visee}"; else echo "trou $((bas + entetes)) ${visee}"; fi
}
for cible in ${destinations//,/ }; do total=$((total + 1)); sonder "$cible" > "${travail}/${total}" & done
wait
n=0; plus_petite=999999
for cible in ${destinations//,/ }; do
    n=$((n + 1)); read -r verdict taille visee < "${travail}/${n}"
    case $verdict in
        ok) passees=$((passees + 1)); detail+="${detail:+, }${cible} ${taille}" ;;
        reduit) if (( exiger == 1 )); then signaler $WARNING "${cible} : ${taille} octets au plus pour ${visee} voulus"; else passees=$((passees + 1)); detail+="${detail:+, }${cible} environ ${taille}, annoncé par le réseau"; fi ;;
        trou) signaler $CRITICAL "${cible} : les paquets de ${visee} octets disparaissent sans message, il en passe environ ${taille}" ;;
        *) signaler $UNKNOWN "${cible} ne répond pas au ping" ;;
    esac
    (( taille > 0 && taille < plus_petite )) && plus_petite=$taille
done
mesure destinations "$total"
(( plus_petite < 999999 )) && mesure taille_minimale "$plus_petite" "B"
conclure "${passees} destination(s) sur ${total} : ${detail}"
