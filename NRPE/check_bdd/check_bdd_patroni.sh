#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_bdd_patroni.sh
# Description : Supervise un cluster PostgreSQL Patroni par son API REST :
#               présence d'un leader unique, état de chaque membre, retard
#               de réplication des réplicas, nombre de membres attendu,
#               timeline commune et mode maintenance (pause)
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_bdd_patroni.sh <ip> [-p <port>] [-S] [-k]
#               [-n <membres>] [-w <Mo>] [-c <Mo>] [-C <credentials>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# N'importe quel membre répond pour tout le cluster (GET /cluster) : la sonde
# peut viser l'adresse d'un nœud ou celle du VIP. Contrôles :
#   - aucun leader (ou standby_leader)              → CRITICAL
#   - plusieurs leaders                             → CRITICAL (split-brain)
#   - membre ni « running » ni « streaming »        → CRITICAL
#     (stopped, crashed, start failed, restarting…)
#   - moins de membres que -n                       → CRITICAL (défaut : 0 = pas de contrôle)
#   - retard d'un réplica ≥ -w / -c Mo              → WARNING / CRITICAL (défaut 16 / 128)
#     (« unknown » : réplica qui ne reçoit rien     → CRITICAL)
#   - membres sur des timelines différentes         → WARNING
#     (réplica qui n'a pas suivi la dernière bascule)
#   - cluster en pause (patronictl pause)           → WARNING
#     (plus aucune bascule automatique)
#   - redémarrage en attente (pending_restart)      → WARNING
#
# API sans authentification en lecture par défaut ; si restapi.authentication
# s'applique aussi aux GET (allowlist, certificats), identifiants dans le
# fichier -C (défaut /etc/centreon/patroni_credentials.conf, absent = aucun) :
#   PATRONI_USER="supervision"
#   PATRONI_PASS="..."
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Cluster de trois nœuds :
#   ./check_bdd_patroni.sh 10.32.72.10 -n 3
#
#   API en HTTPS avec certificat interne :
#   ./check_bdd_patroni.sh 10.32.72.10 -S -k -n 3
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_bdd_patroni.sh $HOSTADDRESS$ -n 3
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

hote=""
port=8008
https=0
insecure=0
membres_attendus=0
seuil_warning=16
seuil_critical=128
fichier_creds="/etc/centreon/patroni_credentials.conf"
creds_explicite=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse d'un membre du cluster ou du VIP (premier argument)
  -p  Port de l'API REST Patroni (défaut 8008)
  -S  HTTPS
  -k  Ne pas vérifier le certificat
  -n  Nombre de membres attendus (défaut : pas de contrôle)
  -w  Retard d'un réplica avant WARNING, en Mo (défaut 16)
  -c  Retard d'un réplica avant CRITICAL, en Mo (défaut 128)
  -C  Fichier d'identifiants PATRONI_USER / PATRONI_PASS (défaut /etc/centreon/patroni_credentials.conf)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    hote=$1
    shift
fi

while getopts "p:Skn:w:c:C:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) https=1 ;;
        k) insecure=1 ;;
        n) membres_attendus="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$hote" ]] && { echo "UNKNOWN - Adresse manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
for outil in curl jq; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

options_curl=(-s -S --max-time "$delai" -w '\n%{http_code}')
(( insecure == 1 )) && options_curl+=(-k)
config_curl=""
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
    if [[ -n "${PATRONI_USER:-}" ]]; then
        # Identifiants passés par un fichier de configuration curl : jamais
        # dans la liste des processus
        config_curl=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
        trap 'rm -f "$config_curl"' EXIT
        chmod 600 "$config_curl"
        printf 'user = "%s:%s"\n' "${PATRONI_USER//\"/\\\"}" "${PATRONI_PASS//\"/\\\"}" > "$config_curl"
        options_curl+=(--config "$config_curl")
    fi
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

schema="http"
(( https == 1 )) && schema="https"
prefixe="Patroni ${hote}:${port}"
reponse=$(curl "${options_curl[@]}" "${schema}://${hote}:${port}/cluster" 2>&1)
code_http=$(tail -1 <<< "$reponse")
corps=$(sed '$d' <<< "$reponse")
if [[ "$code_http" == "000" ]]; then
    echo "CRITICAL - ${prefixe} : API injoignable ($(head -1 <<< "$corps" | sed 's/^curl: ([0-9]*) //' | cut -c1-120))"
    exit $CRITICAL
fi
[[ "$code_http" != "200" ]] && { echo "CRITICAL - ${prefixe} : HTTP ${code_http} sur /cluster"; exit $CRITICAL; }
jq -e '.members | type == "array"' >/dev/null 2>&1 <<< "$corps" || { echo "UNKNOWN - ${prefixe} : réponse inattendue (pas de liste de membres)"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

seuil_w_octets=$((seuil_warning * 1048576))
seuil_c_octets=$((seuil_critical * 1048576))
nb_membres=0
leaders=()
timelines=()
retard_max=0
while IFS=$'\x1f' read -r nom role etat_membre retard timeline redemarrage; do
    [[ -z "$nom" ]] && continue
    nb_membres=$((nb_membres + 1))
    [[ "$role" == "leader" || "$role" == "standby_leader" ]] && leaders+=("$nom")
    [[ -n "$timeline" ]] && timelines+=("$timeline")
    case $etat_membre in
        running|streaming) ;;
        *) signaler $CRITICAL "${nom} (${role}) en état « ${etat_membre} »" ;;
    esac
    [[ "$redemarrage" == "true" ]] && signaler $WARNING "${nom} : redémarrage en attente (paramètre modifié)"
    if [[ "$role" != "leader" && "$role" != "standby_leader" && "$etat_membre" =~ ^(running|streaming)$ ]]; then
        if [[ "$retard" == "unknown" ]]; then
            signaler $CRITICAL "${nom} : retard inconnu (ne reçoit plus le flux de réplication)"
        elif [[ "$retard" =~ ^[0-9]+$ ]]; then
            (( retard > retard_max )) && retard_max=$retard
            if (( retard >= seuil_c_octets )); then
                signaler $CRITICAL "${nom} en retard de $((retard / 1048576)) Mo"
            elif (( retard >= seuil_w_octets )); then
                signaler $WARNING "${nom} en retard de $((retard / 1048576)) Mo"
            fi
        fi
    fi
done < <(jq -r '.members[] | [.name, .role, .state, ((.lag // 0) | tostring), ((.timeline // "") | tostring), ((.pending_restart // false) | tostring)] | join("\u001f")' <<< "$corps")

if (( ${#leaders[@]} == 0 )); then
    signaler $CRITICAL "aucun leader"
elif (( ${#leaders[@]} > 1 )); then
    signaler $CRITICAL "plusieurs leaders : ${leaders[*]}"
fi
(( membres_attendus > 0 && nb_membres < membres_attendus )) && signaler $CRITICAL "${nb_membres} membre(s) sur ${membres_attendus} attendus"
nb_timelines=$(printf '%s\n' "${timelines[@]}" | sort -u | grep -c .)
(( nb_timelines > 1 )) && signaler $WARNING "membres sur ${nb_timelines} timelines différentes"
[[ "$(jq -r '.pause // false' <<< "$corps")" == "true" ]] && signaler $WARNING "cluster en pause (bascule automatique suspendue)"

retard_mo=$((retard_max / 1048576))
perfdata="'membres'=${nb_membres};;${membres_attendus}:;0 'retard_max'=${retard_mo}MB;${seuil_warning};${seuil_critical};0"
texte_ok="${nb_membres} membre(s), leader ${leaders[0]:-?}, retard maximal ${retard_mo} Mo"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / } | ${perfdata}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok} | ${perfdata}"
exit $OK
