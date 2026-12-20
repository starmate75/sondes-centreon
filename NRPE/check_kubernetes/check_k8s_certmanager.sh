#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_certmanager.sh
# Description : Surveille cert-manager dans un cluster Kubernetes : certificats
#               non prêts, renouvellement en retard ou en échec, échéance
#               proche, et émetteurs (Issuer, ClusterIssuer) hors service
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_k8s_certmanager.sh -m <certificats|emetteurs> [-n <namespace>]
#               [-k <kubeconfig>] [-C <contexte>] [-E <regex_exclusion>]
#               [-w <jours>] [-c <jours>] [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

mode="certificats"
namespace=""
kubeconfig=""
contexte=""
exclusion=""
seuil_warning=14
seuil_critical=7
libelle="cert-manager"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        certificats Certificates non prêts ou à moins de -c jours de
                    l'échéance (CRITICAL), dont le renouvellement prévu est
                    dépassé, qui échouent à l'émission ou à moins de -w jours
                    de l'échéance (WARNING) (défaut)
        emetteurs   Issuer et ClusterIssuer non prêts (compte ACME refusé,
                    secret de l'autorité absent…) : plus aucun renouvellement
  -n  Namespace ciblé (défaut : tous)
  -k  Fichier kubeconfig
  -C  Contexte kubectl
  -E  Exclure les objets dont le nom correspond à cette regex
  -w  Seuil warning en jours avant échéance (défaut 14)
  -c  Seuil critical en jours avant échéance (défaut 7)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

cert-manager renouvelle aux deux tiers de la durée de vie : un certificat
de 90 jours à moins de 14 jours de l'échéance a déjà raté son renouvellement.
Prérequis : kubectl et jq, droit de lecture sur les ressources cert-manager.io.
AIDE
}

while getopts "m:n:k:C:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        n) namespace="$OPTARG" ;;
        k) kubeconfig="$OPTARG" ;;
        C) contexte="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v kubectl >/dev/null 2>&1 || { echo "UNKNOWN - kubectl introuvable"; exit $UNKNOWN; }
command -v jq      >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

arguments=()
[[ -n "$kubeconfig" ]] && arguments+=(--kubeconfig "$kubeconfig")
[[ -n "$contexte"   ]] && arguments+=(--context "$contexte")
portee=(--all-namespaces)
[[ -n "$namespace" ]] && portee=(-n "$namespace")

case "$mode" in
    certificats) ressources="certificates.cert-manager.io" ;;
    # Les ClusterIssuer n'ont pas de namespace : -n ne restreint que les Issuer
    emetteurs)   ressources="issuers.cert-manager.io,clusterissuers.cert-manager.io" ;;
    *) echo "UNKNOWN - Mode inconnu : ${mode} (certificats, emetteurs)"; exit $UNKNOWN ;;
esac

sortie=$(timeout "$delai" kubectl "${arguments[@]}" get "$ressources" "${portee[@]}" -o json 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL; }
if echo "$sortie" | grep -q "the server doesn't have a resource type"; then
    echo "UNKNOWN - ${libelle} : cert-manager n'est pas installé sur ce cluster"
    exit $UNKNOWN
fi
if [[ $code -ne 0 ]] || ! echo "$sortie" | jq -e . >/dev/null 2>&1; then
    echo "CRITICAL - ${libelle} : cluster injoignable ($(echo "$sortie" | head -1 | cut -c1-120))"
    exit $CRITICAL
fi

case "$mode" in
    certificats)
        # Une ligne par certificat : nom, prêt, raison, jours restants (-1 inconnu),
        # heures de retard sur le renouvellement prévu, tentatives d'émission échouées.
        # TZ=UTC : jq 1.6 décale fromdateiso8601 d'une heure en heure d'été
        lignes=$(echo "$sortie" | TZ=UTC jq -r --arg exclusion "$exclusion" --arg sep "$SEP" '.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | ([.status.conditions[]? | select(.type == "Ready")] | first // {}) as $pret
            | [ (.metadata.namespace + "/" + .metadata.name),
                ($pret.status // "Unknown"),
                ($pret.reason // "-"),
                (if .status.notAfter then ((.status.notAfter | fromdateiso8601) - now) / 86400 | floor else -1 end),
                (if .status.renewalTime then (now - (.status.renewalTime | fromdateiso8601)) / 3600 | floor else 0 end),
                (.status.failedIssuanceAttempts // 0) ]
            | map(tostring) | join($sep)')
        [[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun certificat | 'certificats'=0;;;0"; exit $OK; }

        total=0; critiques=""; avertissements=""; mini=""
        while IFS="$SEP" read -r nom pret raison jours retard echecs; do
            [[ -z "$nom" ]] && continue
            total=$((total + 1))
            [[ "$jours" -ge 0 ]] && { [[ -z "$mini" || "$jours" -lt "$mini" ]] && mini="$jours"; }
            if [[ "$pret" != "True" ]]; then
                critiques+="${nom}(${raison}) "
            elif [[ "$jours" -ge 0 && "$jours" -le "$seuil_critical" ]]; then
                critiques+="${nom}(${jours}j) "
            elif [[ "$echecs" -gt 0 ]]; then
                avertissements+="${nom}(${echecs}_echecs_emission) "
            elif [[ "$retard" -gt 1 ]]; then
                # Une heure de marge : le renouvellement prend quelques minutes
                avertissements+="${nom}(renouvellement_en_retard_${retard}h) "
            elif [[ "$jours" -ge 0 && "$jours" -le "$seuil_warning" ]]; then
                avertissements+="${nom}(${jours}j) "
            fi
        done <<< "$lignes"

        perfdata="'jours_restants_min'=${mini:-0};${seuil_warning};${seuil_critical};0 'certificats_en_defaut'=$(echo "$critiques" | wc -w);;1;0 'certificats'=${total};;;0"
        if [[ -n "$critiques" ]]; then
            echo "CRITICAL - ${libelle} : $(echo "$critiques" | wc -w)/${total} certificat(s) en défaut : $(echo "${critiques}${avertissements}" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        elif [[ -n "$avertissements" ]]; then
            echo "WARNING - ${libelle} : $(echo "$avertissements" | wc -w)/${total} certificat(s) à surveiller : $(echo "$avertissements" | cut -c1-150)| ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} certificat(s) prêts, échéance la plus proche dans ${mini:-?} jour(s) | ${perfdata}"
        exit $OK
        ;;

    emetteurs)
        total=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '[.items[] | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))] | length')
        hors_service=$(echo "$sortie" | jq -r --arg exclusion "$exclusion" '[.items[]
            | select($exclusion == "" or ((.metadata.name | test($exclusion)) | not))
            | ([.status.conditions[]? | select(.type == "Ready")] | first // {}) as $pret
            | select(($pret.status // "Unknown") != "True")
            | .kind + "/" + (if .metadata.namespace then .metadata.namespace + "/" else "" end) + .metadata.name + "(" + ($pret.reason // "Unknown") + ")"] | join(" ")')
        nombre=$(echo "$hors_service" | wc -w)
        perfdata="'emetteurs_hors_service'=${nombre};;1;0 'emetteurs'=${total};;;0"
        [[ "$total" -eq 0 ]] && { echo "OK - ${libelle} : aucun émetteur | ${perfdata}"; exit $OK; }
        if [[ "$nombre" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : ${nombre}/${total} émetteur(s) hors service : $(echo "$hors_service" | cut -c1-150) | ${perfdata}"; exit $CRITICAL
        fi
        echo "OK - ${libelle} : ${total} émetteur(s) prêts | ${perfdata}"
        exit $OK
        ;;
esac
