#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ovirt.sh
# Description : Supervise une infrastructure oVirt ou RHV via son API REST :
#               état des hôtes et des domaines de stockage, VM non réactives et
#               santé du moteur
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_ovirt.sh -H <moteur> -u <utilisateur@profil> -p <motdepasse>
#               -m <hotes|stockage|vm|moteur> [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
utilisateur=""
motdepasse=""
mode=""
seuil_warning=""
seuil_critical=""
libelle=""
ignorer_certificat=0
delai=30

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <moteur> -u <utilisateur@profil> -p <motdepasse> -m <mode> [options]

  -H  Adresse du moteur oVirt/RHV (obligatoire)
  -u  Utilisateur, ex: admin@internal (obligatoire)
  -p  Mot de passe (obligatoire)
  -m  Mode (obligatoire) :
        hotes    hôtes qui ne sont pas en état up
        stockage domaines de stockage inactifs ou trop remplis
        vm       VM en état non réactif ou inconnu
        moteur   disponibilité de l'API du moteur
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "H:u:p:m:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"        ]] && { echo "UNKNOWN - Moteur manquant (-H)";       exit $UNKNOWN; }
[[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)";  exit $UNKNOWN; }
[[ -z "$motdepasse"  ]] && { echo "UNKNOWN - Mot de passe manquant (-p)"; exit $UNKNOWN; }
[[ -z "$mode"        ]] && { echo "UNKNOWN - Mode manquant (-m)";         exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="oVirt"

arguments=(-s -S --max-time "$delai"
           -H "Accept: application/json" -H "Version: 4")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

interroger() {
    curl "${arguments[@]}" --config <(option_curl user "${utilisateur}:${motdepasse}") "https://${hote}/ovirt-engine/api$1" 2>/dev/null
}

verifier() {
    local reponse="$1"
    if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : moteur injoignable ou identifiants refusés sur ${hote}"
        exit $CRITICAL
    fi
}

case "$mode" in
    moteur)
        reponse=$(interroger "")
        verifier "$reponse"
        version=$(echo "$reponse" | jq -r '.product_info.version.full_version // "inconnue"' 2>/dev/null)
        echo "OK - ${libelle} : moteur joignable (version ${version}) | 'disponible'=1;;;0;1"
        exit $OK
        ;;

    hotes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/hosts")
        verifier "$reponse"

        total=$(echo "$reponse" | jq -r '[.host[]?] | length' 2>/dev/null)
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun hôte retourné"; exit $UNKNOWN; }
        anormaux=$(echo "$reponse" | jq -r '[.host[]? | select(.status != "up")] | length' 2>/dev/null)
        noms=$(echo "$reponse" | jq -r '[.host[]? | select(.status != "up") | .name + "(" + .status + ")"] | join(" ")' 2>/dev/null | cut -c1-150)

        perfdata="'hotes_anormaux'=${anormaux:-0};${seuil_warning};${seuil_critical};0 'hotes'=${total:-0};;;0"
        if [[ "${anormaux:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${anormaux}/${total} hôte(s) hors service : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "${anormaux:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${anormaux}/${total} hôte(s) hors service : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} hôte(s), tous up | ${perfdata}"
        exit $OK
        ;;

    stockage)
        [[ -z "$seuil_warning"  ]] && seuil_warning=85
        [[ -z "$seuil_critical" ]] && seuil_critical=95
        reponse=$(interroger "/storagedomains")
        verifier "$reponse"

        inactifs=$(echo "$reponse" | jq -r '[.storage_domain[]? | select(.external_status != null and .external_status != "ok") | .name] | join(" ")' 2>/dev/null)
        pire=$(echo "$reponse" | jq -r '[.storage_domain[]? |
            select((.available // 0 | tonumber) + (.used // 0 | tonumber) > 0) |
            { nom: .name, taux: ((.used // 0 | tonumber) * 100 / (((.available // 0 | tonumber) + (.used // 0 | tonumber)))) }]
            | sort_by(.taux) | last // empty' 2>/dev/null)
        [[ -z "$pire" ]] && { echo "UNKNOWN - ${libelle} : aucun domaine de stockage exploitable"; exit $UNKNOWN; }

        nom_domaine=$(echo "$pire" | jq -r '.nom')
        taux=$(echo "$pire" | jq -r '.taux' | awk '{ printf "%.1f", $1 }')
        total=$(echo "$reponse" | jq -r '[.storage_domain[]?] | length' 2>/dev/null)
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'domaines'=${total:-0};;;0"

        if [[ -n "$inactifs" ]]; then
            echo "CRITICAL - ${libelle} : domaine(s) en défaut : ${inactifs} | ${perfdata}"
            exit $CRITICAL
        fi
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${nom_domaine} occupé à ${taux}% | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${nom_domaine} occupé à ${taux}% | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} domaine(s), plus rempli ${nom_domaine} à ${taux}% | ${perfdata}"
        exit $OK
        ;;

    vm)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=3
        reponse=$(interroger "/vms")
        verifier "$reponse"

        total=$(echo "$reponse" | jq -r '[.vm[]?] | length' 2>/dev/null)
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune VM retournée"; exit $UNKNOWN; }
        anormales=$(echo "$reponse" | jq -r '[.vm[]? | select(.status == "not_responding" or .status == "unknown" or .status == "paused")] | length' 2>/dev/null)
        noms=$(echo "$reponse" | jq -r '[.vm[]? | select(.status == "not_responding" or .status == "unknown" or .status == "paused") | .name + "(" + .status + ")"] | join(" ")' 2>/dev/null | cut -c1-150)

        perfdata="'vm_anormales'=${anormales:-0};${seuil_warning};${seuil_critical};0 'vm'=${total:-0};;;0"
        if [[ "${anormales:-0}" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${anormales}/${total} VM en défaut : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "${anormales:-0}" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${anormales}/${total} VM en défaut : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} VM, aucune en défaut | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (hotes, stockage, vm, moteur)"
        exit $UNKNOWN
        ;;
esac
