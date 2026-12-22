#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_etcd.sh
# Description : Surveille le magasin etcd d'un cluster Kubernetes : santé des
#               membres, présence d'un leader, taille de la base par rapport au
#               quota et latence de consensus
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_k8s_etcd.sh -m <sante|membres|taille|latence>
#               [-E <points_terminaison>] [-P <cert>] [-K <cle>] [-A <ca>]
#               [-w <warn>] [-c <crit>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# etcd refuse les écritures au-delà de son quota, 2 Go par défaut (si le statut ne le donne pas)
readonly QUOTA_DEFAUT=2147483648
# awk formaterait les décimales avec une virgule sous une locale française
export LC_ALL=C

mode="sante"
points="https://127.0.0.1:2379"
certificat="/etc/kubernetes/pki/etcd/server.crt"
cle="/etc/kubernetes/pki/etcd/server.key"
autorite="/etc/kubernetes/pki/etcd/ca.crt"
seuil_warning=""
seuil_critical=""
libelle="etcd"
delai=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        sante   santé rapportée par chaque point de terminaison (défaut)
        membres membres du quorum et présence d'un leader
        taille  taille de la base rapportée au quota, en pourcentage
        latence durée de consensus observée, en millisecondes
  -E  Points de terminaison séparés par des virgules (défaut https://127.0.0.1:2379)
  -P  Certificat client (défaut /etc/kubernetes/pki/etcd/server.crt)
  -K  Clé privée (défaut /etc/kubernetes/pki/etcd/server.key)
  -A  Autorité de certification (défaut /etc/kubernetes/pki/etcd/ca.crt)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 20)

À exécuter sur un nœud maître, avec les droits de lecture sur les certificats etcd.
AIDE
}

while getopts "m:E:P:K:A:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        E) points="$OPTARG" ;;
        P) certificat="$OPTARG" ;;
        K) cle="$OPTARG" ;;
        A) autorite="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v etcdctl >/dev/null 2>&1 || { echo "UNKNOWN - etcdctl introuvable"; exit $UNKNOWN; }
command -v jq      >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

# --cluster : etcdctl suit la liste des membres pour interroger chacun d'eux,
# pas seulement le point de terminaison local
arguments=(--endpoints "$points" --cacert "$autorite" --cert "$certificat" --key "$cle"
           --dial-timeout "${delai}s" --command-timeout "${delai}s")

# Les journaux d'etcdctl (format JSON, champ level) sortent sur stderr et
# casseraient l'analyse JSON du résultat ; les vraies erreurs restent
executer() {
    timeout "$delai" etcdctl "${arguments[@]}" "$@" 2>&1 | grep -v '^{"level":'
}

droits_insuffisants() {
    echo "$1" | grep -qiE 'permission denied|no such file'
}

case "$mode" in
    sante)
        # endpoint health ne sort pas en JSON de façon fiable selon les versions
        sortie=$(executer endpoint health --cluster)
        if droits_insuffisants "$sortie"; then
            echo "UNKNOWN - ${libelle} : certificats etcd illisibles (droits root nécessaires)"
            exit $UNKNOWN
        fi

        sains=$(echo "$sortie" | grep -c ' is healthy')
        malades=$(echo "$sortie" | grep -c ' is unhealthy')
        total=$((sains + malades))
        [[ "$total" -eq 0 ]] && \
            { echo "CRITICAL - ${libelle} : aucun point de terminaison ne répond ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        perfdata="'points_sains'=${sains};;;0;${total} 'points_malades'=${malades};;;0"
        if [[ "$malades" -gt 0 ]]; then
            noms=$(echo "$sortie" | grep ' is unhealthy' | awk '{print $1}' | tr '\n' ' ')
            echo "CRITICAL - ${libelle} : ${malades}/${total} point(s) de terminaison en défaut : ${noms}| ${perfdata}"
            exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${sains} point(s) de terminaison sain(s) | ${perfdata}"
        exit $OK
        ;;

    membres)
        sortie=$(executer -w json member list)
        droits_insuffisants "$sortie" && { echo "UNKNOWN - ${libelle} : certificats etcd illisibles (droits root nécessaires)"; exit $UNKNOWN; }
        if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : etcd injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi
        total=$(echo "$sortie" | jq -r '[.members[]?] | length')
        # Un membre ajouté mais jamais démarré n'a pas encore de nom
        sans_nom=$(echo "$sortie" | jq -r '[.members[]? | select((.name // "") == "")] | length')

        # Un membre arrêté manque à la réponse de endpoint status, qui renvoie quand même les autres
        etat=$(executer -w json endpoint status --cluster | grep '^\[')
        joignables=0; leaders=0
        if echo "$etat" | jq -e . >/dev/null 2>&1; then
            joignables=$(echo "$etat" | jq -r 'length')
            leaders=$(echo "$etat" | jq -r '[.[] | select(.Status.header.member_id == .Status.leader)] | length')
        fi
        perfdata="'membres'=${total};;;0 'membres_joignables'=${joignables};;;0;${total}"

        # Un quorum se perd dès que la moitié des membres tombe
        quorum=$(( total / 2 + 1 ))
        if [[ "$joignables" -lt "$quorum" ]]; then
            echo "CRITICAL - ${libelle} : ${joignables}/${total} membre(s) joignable(s), quorum de ${quorum} non atteint | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "$leaders" -eq 0 ]]; then
            echo "CRITICAL - ${libelle} : aucun leader élu | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ "$joignables" -lt "$total" || "$sans_nom" -gt 0 ]]; then
            echo "WARNING - ${libelle} : ${joignables}/${total} membre(s) joignable(s), quorum conservé | ${perfdata}"
            exit $WARNING
        fi
        leader=$(echo "$etat" | jq -r '[.[] | select(.Status.header.member_id == .Status.leader) | .Endpoint] | first')
        echo "OK - ${libelle} : ${total} membre(s) joignables, leader ${leader} | ${perfdata}"
        exit $OK
        ;;

    taille)
        [[ -z "$seuil_warning"  ]] && seuil_warning=70
        [[ -z "$seuil_critical" ]] && seuil_critical=85
        sortie=$(executer -w json endpoint status --cluster | grep '^\[')
        if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : etcd injoignable ($(executer endpoint status | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi
        octets=$(echo "$sortie" | jq -r '[.[]?.Status.dbSize] | max // 0')
        utiles=$(echo "$sortie" | jq -r '[.[]?.Status.dbSizeInUse // 0] | max // 0')
        quota=$(echo "$sortie" | jq -r --argjson defaut "$QUOTA_DEFAUT" '[.[]?.Status.dbSizeQuota // empty] | max // $defaut')
        mo=$(awk -v o="$octets" 'BEGIN{ printf "%.1f", o/1048576 }')
        mo_utiles=$(awk -v o="$utiles" 'BEGIN{ printf "%.1f", o/1048576 }')
        taux=$(awk -v o="$octets" -v q="$quota" 'BEGIN{ printf "%.1f", o*100/q }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'taille'=${mo}MB;;;0 'taille_utile'=${mo_utiles}MB;;;0"

        # Le quota porte sur la taille du fichier, défragmentation comprise : l'écart avec
        # la taille utile est récupérable par etcdctl defrag
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : base de ${mo} Mo (${mo_utiles} Mo utiles), ${taux}% du quota, risque de blocage des écritures | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : base de ${mo} Mo (${mo_utiles} Mo utiles), ${taux}% du quota | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : base de ${mo} Mo (${mo_utiles} Mo utiles), ${taux}% du quota | ${perfdata}"
        exit $OK
        ;;

    latence)
        [[ -z "$seuil_warning"  ]] && seuil_warning=100
        [[ -z "$seuil_critical" ]] && seuil_critical=500
        debut=$(date +%s%N)
        sortie=$(executer -w json endpoint status --cluster | grep '^\[')
        fin=$(date +%s%N)
        if ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
            echo "CRITICAL - ${libelle} : etcd injoignable ($(executer endpoint status | head -1 | cut -c1-120))"
            exit $CRITICAL
        fi
        millisecondes=$(( (fin - debut) / 1000000 ))
        perfdata="'latence'=${millisecondes}ms;${seuil_warning};${seuil_critical};0"

        if [[ "$millisecondes" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${millisecondes} ms pour interroger le cluster | ${perfdata}"; exit $CRITICAL
        elif [[ "$millisecondes" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${millisecondes} ms pour interroger le cluster | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${millisecondes} ms pour interroger le cluster | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, membres, taille, latence)"
        exit $UNKNOWN
        ;;
esac
