#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_pure_storage.sh
# Description : Supervise une baie Pure Storage FlashArray via son API REST :
#               occupation et taux de réduction, composants matériels en défaut
#               et réplications en retard
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_pure_storage.sh -H <baie> -T <jeton_api>
#               -m <capacite|materiel|replication> [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly VERSION_API="2.21"

hote=""
jeton_api=""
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
Usage: $(basename "$0") -H <baie> -T <jeton_api> -m <mode> [options]

  -H  Adresse de la baie FlashArray (obligatoire)
  -T  Jeton d'API (obligatoire)
  -m  Mode (obligatoire) :
        capacite    occupation de la baie et taux de réduction des données
        materiel    composants matériels en état critique
        replication liaisons de réplication non connectées
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "H:T:m:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        T) jeton_api="$OPTARG" ;;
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

[[ -z "$hote"      ]] && { echo "UNKNOWN - Baie manquante (-H)";   exit $UNKNOWN; }
[[ -z "$jeton_api" ]] && { echo "UNKNOWN - Jeton manquant (-T)";   exit $UNKNOWN; }
[[ -z "$mode"      ]] && { echo "UNKNOWN - Mode manquant (-m)";    exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Pure Storage"

arguments=(-s -S --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

# L'API v2 échange le jeton d'API contre un jeton de session à durée limitée
jeton_session=$(curl "${arguments[@]}" -D - -o /dev/null -X POST \
    "https://${hote}/api/${VERSION_API}/login" --config <(option_curl header "api-token: ${jeton_api}") 2>/dev/null \
    | grep -i '^x-auth-token:' | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')

if [[ -z "$jeton_session" ]]; then
    echo "CRITICAL - ${libelle} : baie injoignable ou jeton d'API refusé sur ${hote}"
    exit $CRITICAL
fi

interroger() {
    curl "${arguments[@]}" "https://${hote}/api/${VERSION_API}$1" \
        --config <(option_curl header "x-auth-token: ${jeton_session}") 2>/dev/null
}

verifier() {
    local reponse="$1"
    if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : réponse illisible de la baie"
        exit $CRITICAL
    fi
}

case "$mode" in
    capacite)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        reponse=$(interroger "/arrays?space=true"); verifier "$reponse"

        utilise=$(echo "$reponse" | jq -r '.items[0].space.total_physical // 0')
        capacite=$(echo "$reponse" | jq -r '.items[0].capacity // 0')
        reduction=$(echo "$reponse" | jq -r '.items[0].space.data_reduction // 0')
        nom_baie=$(echo "$reponse" | jq -r '.items[0].name // "?"')
        [[ "${capacite:-0}" == "0" ]] && { echo "UNKNOWN - ${libelle} : capacité illisible"; exit $UNKNOWN; }

        taux=$(awk -v u="$utilise" -v c="$capacite" 'BEGIN{ printf "%.1f", u*100/c }')
        reduction=$(awk -v r="$reduction" 'BEGIN{ printf "%.1f", r }')
        to=$(awk -v c="$capacite" 'BEGIN{ printf "%.1f", c/1099511627776 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'capacite'=${to}TB;;;0 'reduction'=${reduction};;;0"

        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} ${nom_baie} : ${taux}% de ${to} To utilisés (réduction x${reduction}) | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} ${nom_baie} : ${taux}% de ${to} To utilisés (réduction x${reduction}) | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} ${nom_baie} : ${taux}% de ${to} To utilisés, réduction x${reduction} | ${perfdata}"
        exit $OK
        ;;

    materiel)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/hardware"); verifier "$reponse"

        total=$(echo "$reponse" | jq -r '[.items[]?] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun composant retourné par la baie"; exit $UNKNOWN; }
        en_defaut=$(echo "$reponse" | jq -r '[.items[]? | select(.status != "ok" and .status != "not_installed" and .status != null)] | length')
        noms=$(echo "$reponse" | jq -r '[.items[]? | select(.status != "ok" and .status != "not_installed" and .status != null) | .name + "(" + .status + ")"] | join(" ")' | cut -c1-150)

        perfdata="'composants_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'composants'=${total};;;0"
        if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_defaut} composant(s) en défaut : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_defaut} composant(s) en défaut : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} composant(s), aucun en défaut | ${perfdata}"
        exit $OK
        ;;

    replication)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/array-connections"); verifier "$reponse"

        total=$(echo "$reponse" | jq -r '[.items[]?] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune liaison de réplication déclarée"; exit $UNKNOWN; }
        coupees=$(echo "$reponse" | jq -r '[.items[]? | select(.status != "connected")] | length')
        noms=$(echo "$reponse" | jq -r '[.items[]? | select(.status != "connected") | .name + "(" + (.status // "?") + ")"] | join(" ")' | cut -c1-150)

        perfdata="'liaisons_coupees'=${coupees};${seuil_warning};${seuil_critical};0 'liaisons'=${total};;;0"
        if [[ "$coupees" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${coupees}/${total} liaison(s) de réplication coupée(s) : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$coupees" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${coupees}/${total} liaison(s) de réplication coupée(s) : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} liaison(s) de réplication connectée(s) | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (capacite, materiel, replication)"
        exit $UNKNOWN
        ;;
esac
