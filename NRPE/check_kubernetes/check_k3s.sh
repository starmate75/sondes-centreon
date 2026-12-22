#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k3s.sh
# Description : Vérifie un nœud K3s ou RKE2 de l'intérieur : service en marche,
#               expiration des certificats internes, taille de la base intégrée
#               et âge des instantanés etcd
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_k3s.sh [-d <valeur>] [-w <n>] [-c <n>] [-s <n>]
#               [-a <n>] [-S] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# K3s et RKE2 renouvellent leurs certificats d'un an au démarrage, quand il
# leur reste moins de 120 jours : un nœud jamais redémarré finit par perdre
# l'accès au cluster. L'alerte signifie donc simplement « redémarrer le service
# avant telle date ».
#
# Répertoires réservés à root : exécuter par sudo.
#
# Contrôles :
#   - service k3s, k3s-agent, rke2-server ou rke2-agent arrêté → CRITICAL
#   - certificat interne expirant dans moins de -w / -c jours (défaut 60 / 15)
#   - base SQLite ou etcd ≥ -s Mo (défaut 2048) → WARNING
#   - dernier instantané etcd plus vieux que -a heures (facultatif), ou absent
#     → CRITICAL
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Serveur avec etcd intégré, un instantané toutes les 12 h :
#   ./check_k3s.sh -a 13
#
#   --- Commande NRPE sur l'hôte supervisé ---
#   command[check_k3s]=/usr/lib/nagios/plugins/check_k3s.sh
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

donnees_dir=""
seuil_warning=60
seuil_critical=15
taille=2048
age_instantane=""
sans_service=0

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -d  Répertoire de données (défaut : /var/lib/rancher/k3s, sinon
      /var/lib/rancher/rke2)
  -w  Jours avant expiration d'un certificat pour WARNING (défaut 60)
  -c  Jours avant expiration d'un certificat pour CRITICAL (défaut 15)
  -s  Taille de la base intégrée avant WARNING, en Mo (défaut 2048)
  -a  Âge maximal du dernier instantané etcd, en heures (facultatif)
  -S  Ne pas vérifier le service systemd (nœud en conteneur)
AIDE
}

while getopts "d:w:c:s:a:Sh" opt; do
    case $opt in
        d) donnees_dir="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        s) taille="$OPTARG" ;;
        a) age_instantane="$OPTARG" ;;
        S) sans_service=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1"; exit $UNKNOWN; }
for nombre in seuil_warning seuil_critical taille age_instantane; do
    [[ "${!nombre}" =~ ^([0-9]+([.][0-9]+)?)?$ ]] || { echo "UNKNOWN - Valeur numérique attendue pour ${nombre} : ${!nombre}"; exit $UNKNOWN; }
done
for outil in openssl find; do
    command -v "$outil" >/dev/null 2>&1 || { echo "UNKNOWN - ${outil} introuvable"; exit $UNKNOWN; }
done

prefixe="K3s"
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

if [[ -z "$donnees_dir" ]]; then
    donnees_dir=/var/lib/rancher/k3s
    [[ -d "$donnees_dir" ]] || donnees_dir=/var/lib/rancher/rke2
fi
[[ -d "$donnees_dir" ]] || { echo "UNKNOWN - ${prefixe} : ni K3s ni RKE2 sur cette machine (${donnees_dir} absent)"; exit $UNKNOWN; }
[[ -r "${donnees_dir}/agent" && -x "${donnees_dir}/agent" ]] || { echo "UNKNOWN - ${prefixe} : ${donnees_dir} illisible par $(id -un), exécuter par sudo"; exit $UNKNOWN; }
role="agent"
[[ -d "${donnees_dir}/server/tls" ]] && role="serveur"
if (( sans_service == 0 )); then
    service=""
    for unite in k3s k3s-agent rke2-server rke2-agent; do
        systemctl cat "${unite}.service" >/dev/null 2>&1 || continue
        systemctl is-enabled --quiet "${unite}.service" || systemctl is-active --quiet "${unite}.service" || continue
        service=$unite; break
    done
    if [[ -z "$service" ]]; then signaler $WARNING "aucun service K3s ou RKE2 activé"
    elif ! systemctl is-active --quiet "${service}.service"; then signaler $CRITICAL "service ${service} arrêté"; fi
fi
certificats=0; minimum=""; premier=""; illisibles=0
while IFS= read -r fichier; do
    [[ -z "$fichier" ]] && continue
    # Les autorités durent dix ans et leur remplacement est une opération à part
    [[ "$fichier" == *-ca.crt || "$fichier" == *-ca.nochain.crt || "$fichier" == */temporary-certs/* ]] && continue
    fin=$(openssl x509 -noout -enddate -in "$fichier" 2>/dev/null)
    fin=$(date -d "${fin#notAfter=}" +%s 2>/dev/null)
    [[ -z "$fin" ]] && { illisibles=$((illisibles + 1)); continue; }
    certificats=$((certificats + 1))
    restant=$(((fin - $(date +%s)) / 86400))
    [[ -z "$minimum" || $restant -lt $minimum ]] && { minimum=$restant; premier=${fichier##*/}; }
done < <(find "${donnees_dir}/agent" "${donnees_dir}/server/tls" -maxdepth 3 -name '*.crt' -size +0 2>/dev/null)
if (( certificats == 0 )); then signaler $UNKNOWN "aucun certificat lisible dans ${donnees_dir}"
elif (( minimum < seuil_critical )); then signaler $CRITICAL "certificat ${premier} expire dans ${minimum} j, redémarrer le service pour le renouveler"
elif (( minimum < seuil_warning )); then signaler $WARNING "certificat ${premier} expire dans ${minimum} j, redémarrer le service pour le renouveler"; fi
[[ -n "$minimum" ]] && perfdata+="'jours_certificat'=${minimum}j;${seuil_warning}:;${seuil_critical}: "
base=""; octets_base=0
if [[ -f "${donnees_dir}/server/db/state.db" ]]; then base="SQLite"; octets_base=$(stat -c %s "${donnees_dir}/server/db/state.db")
elif [[ -f "${donnees_dir}/server/db/etcd/member/snap/db" ]]; then base="etcd"; octets_base=$(stat -c %s "${donnees_dir}/server/db/etcd/member/snap/db"); fi
if [[ -n "$base" ]]; then
    comparer "$((octets_base / 1048576))" "$taille" "" "base ${base} de $(octets "$octets_base")"
    mesure taille_base "$((octets_base / 1048576))" "Mo" "$taille"
fi
if [[ -n "$age_instantane" ]]; then
    dernier=$(find "${donnees_dir}/server/db/snapshots" -type f -size +0 -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
    if [[ -z "$dernier" ]]; then signaler $CRITICAL "aucun instantané etcd"
    else
        vieux=$(($(date +%s) - ${dernier%.*}))
        comparer "$((vieux / 3600))" "" "$age_instantane" "dernier instantané etcd vieux de $(duree "$vieux")"
        mesure age_instantane "$((vieux / 3600))" "h" "" "$age_instantane"
    fi
fi
conclure "nœud ${role}, ${certificats} certificat(s) valable(s) au moins ${minimum} j${base:+, base ${base} de $(octets "$octets_base")}"
