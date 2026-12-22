#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_k8s_kubelet.sh
# Description : Vérifie un nœud Kubernetes de l'intérieur : services kubelet et
#               containerd, point de santé du kubelet, runtime prêt (CRI), et
#               expiration des certificats client et serveur du kubelet
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_k8s_kubelet.sh -m <sante|certificats> [-P <port_sante>]
#               [-D <dossier_pki>] [-w <jours>] [-c <jours>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="sante"
port=10248
dossier_pki="/var/lib/kubelet/pki"
seuil_warning=30
seuil_critical=7
libelle="Kubelet"
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        sante       services kubelet et containerd actifs, /healthz du kubelet,
                    conditions RuntimeReady et NetworkReady du runtime (défaut)
        certificats jours restants sur les certificats client et serveur du
                    kubelet : sans rotation, le nœud passe NotReady à l'expiration
  -P  Port du point de santé du kubelet (défaut 10248)
  -D  Dossier des certificats du kubelet (défaut /var/lib/kubelet/pki)
  -w  Seuil warning en jours avant expiration (défaut 30)
  -c  Seuil critical en jours (défaut 7)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes par contrôle (défaut 10)

À exécuter sur le nœud, en root (crictl et clés du kubelet) : via sudo depuis NRPE.
AIDE
}

while getopts "m:P:D:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        P) port="$OPTARG" ;;
        D) dossier_pki="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

case "$mode" in
    sante)
        anomalies=""
        for service in kubelet containerd; do
            etat=$(timeout 10 systemctl is-active "$service" 2>/dev/null)
            [[ "$etat" != "active" ]] && anomalies+="${service}=${etat:-absent} "
        done

        sante=$(curl -s -m "$delai" "http://127.0.0.1:${port}/healthz" 2>/dev/null)
        [[ "$sante" != "ok" ]] && anomalies+="healthz=${sante:-injoignable} "

        if command -v crictl >/dev/null 2>&1; then
            command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
            info=$(timeout "$delai" crictl --timeout "${delai}s" info 2>&1)
            if echo "$info" | grep -qi 'permission denied'; then
                echo "UNKNOWN - ${libelle} : droits root nécessaires pour crictl"; exit $UNKNOWN
            fi
            if echo "$info" | jq -e . >/dev/null 2>&1; then
                conditions=$(echo "$info" | jq -r '[.status.conditions[]? | select((.type == "RuntimeReady" or .type == "NetworkReady") and .status != true) | .type + "(" + (.reason // "") + ")"] | join(" ")')
                [[ -n "$conditions" ]] && anomalies+="${conditions} "
            else
                anomalies+="runtime_injoignable "
            fi
        fi

        nombre=$(echo "$anomalies" | wc -w)
        perfdata="'anomalies'=${nombre};;1;0"
        if [[ "$nombre" -gt 0 ]]; then
            echo "CRITICAL - ${libelle} : $(echo "$anomalies" | cut -c1-150)| ${perfdata}"; exit $CRITICAL
        fi
        echo "OK - ${libelle} : kubelet et containerd actifs, healthz ok, runtime prêt | ${perfdata}"
        exit $OK
        ;;

    certificats)
        command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }
        [[ -d "$dossier_pki" ]] || { echo "UNKNOWN - ${libelle} : dossier ${dossier_pki} introuvable (pas un nœud ?)"; exit $UNKNOWN; }
        [[ -r "$dossier_pki/kubelet-client-current.pem" ]] || { echo "UNKNOWN - ${libelle} : certificats illisibles (droits root nécessaires)"; exit $UNKNOWN; }

        mini=""; nom_mini=""; nombre=0; perfdata=""
        # kubelet.crt est l'autosigné de secours, remplacé par kubelet-server-current.pem
        # dès que serverTLSBootstrap est actif : on ne le lit que s'il est seul
        fichiers=("kubelet-client-current.pem" "kubelet-server-current.pem")
        [[ -e "$dossier_pki/kubelet-server-current.pem" ]] || fichiers=("kubelet-client-current.pem" "kubelet.crt")
        for fichier in "${fichiers[@]}"; do
            [[ -e "$dossier_pki/$fichier" ]] || continue
            fin=$(openssl x509 -noout -enddate -in "$dossier_pki/$fichier" 2>/dev/null | cut -d= -f2)
            [[ -z "$fin" ]] && continue
            jours=$(( ($(date -d "$fin" +%s) - $(date +%s)) / 86400 ))
            nombre=$((nombre + 1))
            court="${fichier%-current.pem}"; court="${court%.crt}"
            perfdata+="'${court}'=${jours}d;${seuil_warning};${seuil_critical};0 "
            if [[ -z "$mini" || "$jours" -lt "$mini" ]]; then mini="$jours"; nom_mini="$court"; fi
        done
        [[ "$nombre" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun certificat lisible dans ${dossier_pki}"; exit $UNKNOWN; }

        detail="${nom_mini} expire dans ${mini} jour(s)"
        if [[ "$mini" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${detail} | ${perfdata% }"; exit $CRITICAL
        elif [[ "$mini" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${detail}, la rotation automatique aurait dû le renouveler | ${perfdata% }"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${detail} | ${perfdata% }"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (sante, certificats)"
        exit $UNKNOWN
        ;;
esac
