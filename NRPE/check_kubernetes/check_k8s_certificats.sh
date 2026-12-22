#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_certificats.sh
# Description : Surveille l'expiration des certificats d'un cluster Kubernetes :
#               certificats du plan de contrôle (kubeadm), certificats servis
#               par l'API et secrets TLS gérés par cert-manager
# Date        : 2026-12-22
# Version     : 1.2
# Usage       : ./check_k8s_certificats.sh -m <controle|api|secrets>
#               [-n <namespace>] [-A] [-k <kubeconfig>] [-C <contexte>]
#               [-H <api>] [-w <jours>] [-c <jours>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="controle"
namespace=""
tous_namespaces=0
kubeconfig=""
contexte=""
adresse_api=""
seuil_warning=30
seuil_critical=7
libelle="Certificats Kubernetes"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        controle certificats du plan de contrôle via kubeadm (défaut)
        api      certificat servi par le point d'entrée de l'API
        secrets  secrets de type kubernetes.io/tls du cluster
  -n  Namespace ciblé (mode secrets, défaut : tous)
  -A  Tous les namespaces (défaut)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -H  Adresse hôte:port de l'API (mode api, sinon lue dans le kubeconfig)
  -w  Seuil warning en jours avant expiration (défaut 30)
  -c  Seuil critical en jours avant expiration (défaut 7)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Le mode controle s'exécute sur un nœud maître et demande les droits root.
AIDE
}

while getopts "m:n:k:C:H:w:c:l:t:Ah" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
        A) tous_namespaces=1 ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        H) adresse_api="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Compare un nombre de jours restants aux seuils, l'alerte se déclenche quand il DIMINUE
conclure() {
    local jours="$1" detail="$2" complement="$3"
    local perfdata="'jours_restants'=${jours};${seuil_warning};${seuil_critical};0 ${complement}"
    if [[ "$jours" -le "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
    elif [[ "$jours" -le "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${detail} | ${perfdata}"
    exit $OK
}

case "$mode" in
    controle)
        command -v kubeadm >/dev/null 2>&1 || { echo "UNKNOWN - kubeadm introuvable : exécuter cette sonde sur un nœud maître"; exit $UNKNOWN; }
        sortie=$(timeout "$delai" sudo -n kubeadm certs check-expiration 2>&1)
        code=$?
        [[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
        if echo "$sortie" | grep -qiE 'sudo:|permission denied'; then
            echo "UNKNOWN - ${libelle} : droits root nécessaires pour kubeadm"
            exit $UNKNOWN
        fi
        [[ $code -ne 0 ]] && { echo "CRITICAL - ${libelle} : kubeadm en échec ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        # Colonnes : CERTIFICATE EXPIRES RESIDUAL-TIME ... ; on lit la durée résiduelle
        resultat=$(echo "$sortie" | awk '
            /^[a-z]/ && (/[0-9]+[dhmy]/ || /<invalid>/) {
                nom = $1
                for (i = 2; i <= NF; i++) {
                    # « <invalid> » : expiré ; heures ou minutes : moins d un jour
                    if ($i == "<invalid>" || $i ~ /^[0-9]+[hms]$/) { jours = 0; break }
                    if ($i ~ /^[0-9]+d$/) { jours = $i; gsub(/d/, "", jours); break }
                    if ($i ~ /^[0-9]+y$/) { annees = $i; gsub(/y/, "", annees); jours = annees * 365; break }
                }
                if (jours == "") next
                n++
                if (n == 1 || jours + 0 < mini + 0) { mini = jours; nom_mini = nom }
                jours = ""
            }
            END { printf "%d|%s|%s", n+0, mini, nom_mini }')
        IFS='|' read -r nombre mini nom_mini <<< "$resultat"
        [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune date d'expiration lisible"; exit $UNKNOWN; }

        conclure "$mini" "${nom_mini} expire dans ${mini} jour(s), sur ${nombre} certificat(s)" "'certificats'=${nombre};;;0"
        ;;

    api)
        command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }
        if [[ -z "$adresse_api" ]]; then
            command -v kubectl >/dev/null 2>&1 || { echo "UNKNOWN - kubectl introuvable pour déduire l'adresse de l'API"; exit $UNKNOWN; }
            arguments=()
            [[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
            [[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
            adresse_api=$(timeout "$delai" kubectl "${arguments[@]}" config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null | sed -E 's|^https?://||')
        fi
        [[ -z "$adresse_api" ]] && { echo "UNKNOWN - ${libelle} : adresse de l'API introuvable (-H)"; exit $UNKNOWN; }
        [[ "$adresse_api" != *:* ]] && adresse_api="${adresse_api}:6443"

        fin=$(echo | timeout "$delai" openssl s_client -connect "$adresse_api" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
        [[ -z "$fin" ]] && { echo "CRITICAL - ${libelle} : certificat illisible sur ${adresse_api}"; exit $CRITICAL; }
        horodatage=$(date -d "$fin" +%s 2>/dev/null)
        [[ -z "$horodatage" ]] && { echo "UNKNOWN - ${libelle} : date d'expiration illisible (${fin})"; exit $UNKNOWN; }
        jours=$(( (horodatage - $(date +%s)) / 86400 ))

        conclure "$jours" "l'API ${adresse_api} expire dans ${jours} jour(s)" ""
        ;;

    secrets)
        command -v kubectl >/dev/null 2>&1 || { echo "UNKNOWN - kubectl introuvable"; exit $UNKNOWN; }
        command -v jq      >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
        command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }

        arguments=()
        [[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
        [[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
        portee=(--all-namespaces)
        [[ -n "$namespace" ]] && portee=(-n "$namespace")

        sortie=$(timeout "$delai" kubectl "${arguments[@]}" get secrets "${portee[@]}" --field-selector type=kubernetes.io/tls -o json 2>&1)
        code=$?
        [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1 && \
            { echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"; exit $CRITICAL; }

        lignes=$(echo "$sortie" | jq -r '.items[]? | [(.metadata.namespace + "/" + .metadata.name), (.data."tls.crt" // empty)] | @tsv')
        [[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun secret TLS déclaré | 'certificats'=0;;;0"; exit $OK; }

        nombre=0; mini=99999; nom_mini=""
        while IFS=$'\t' read -r nom certificat_base64; do
            [[ -z "$certificat_base64" ]] && continue
            fin=$(echo "$certificat_base64" | base64 -d 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
            [[ -z "$fin" ]] && continue
            horodatage=$(date -d "$fin" +%s 2>/dev/null)
            [[ -z "$horodatage" ]] && continue
            jours=$(( (horodatage - $(date +%s)) / 86400 ))
            nombre=$((nombre + 1))
            if [[ "$jours" -lt "$mini" ]]; then mini="$jours"; nom_mini="$nom"; fi
        done <<< "$lignes"

        [[ "$nombre" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun certificat exploitable dans les secrets"; exit $UNKNOWN; }
        conclure "$mini" "${nom_mini} expire dans ${mini} jour(s), sur ${nombre} secret(s) TLS" "'certificats'=${nombre};;;0"
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (controle, api, secrets)"
        exit $UNKNOWN
        ;;
esac
