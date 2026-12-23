#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_firewall_api.sh
# Description : Supervise un pare-feu par son API REST, sans SNMP : sessions en
#               cours, état du cluster de haute disponibilité, tunnels VPN et
#               échéance des licences. Prend en charge Fortinet et OPNsense
# Date        : 2026-12-23
# Version     : 1.2
# Usage       : ./check_firewall_api.sh -H <pare-feu> -T <jeton> -F <fortinet|opnsense>
#               -m <sessions|ha|vpn|licence> [-S <secret>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
jeton=""
secret=""
famille="fortinet"
mode="sessions"
seuil_warning=""
seuil_critical=""
libelle="Pare-feu"
ignorer_certificat=0
delai=30

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <pare-feu> -T <jeton> -m <mode> [options]

  -H  Adresse du pare-feu (obligatoire)
  -T  Jeton d'API, ou clé d'API OPNsense (obligatoire)
  -S  Secret d'API OPNsense
  -F  Famille : fortinet (défaut) ou opnsense
  -m  Mode :
        sessions sessions actives (défaut)
        ha       état du cluster de haute disponibilité
        vpn      tunnels VPN montés
        licence  jours restants avant expiration des abonnements
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 30)

Sonde rangée en NRPE : elle consomme une API REST depuis un hôte Linux supervisé.
AIDE
}

while getopts "H:T:S:F:m:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        T) jeton="$OPTARG" ;;
        S) secret="$OPTARG" ;;
        F) famille="$OPTARG" ;;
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

[[ -z "$hote"  ]] && { echo "UNKNOWN - Pare-feu manquant (-H)"; exit $UNKNOWN; }
[[ -z "$jeton" ]] && { echo "UNKNOWN - Jeton d'API manquant (-T)"; exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }

arguments=(-s -S --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

interroger() {
    if [[ "$famille" == "opnsense" ]]; then
        curl "${arguments[@]}" --config <(option_curl user "${jeton}:${secret}") "https://${hote}$1" 2>/dev/null
    else
        curl "${arguments[@]}" --config <(option_curl header "Authorization: Bearer ${jeton}") "https://${hote}$1" 2>/dev/null
    fi
}

verifier() {
    local reponse="$1"
    if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : pare-feu injoignable ou jeton refusé sur ${hote}"
        exit $CRITICAL
    fi
}

case "$famille" in
    fortinet)
        case "$mode" in
            sessions)
                # FortiOS ne publie pas le maximum du modèle : seuils en nombre de sessions
                reponse=$(interroger "/api/v2/monitor/system/resource/usage?scope=global"); verifier "$reponse"
                sessions=$(echo "$reponse" | jq -r '.results.session[0].current // empty' 2>/dev/null)
                [[ "$sessions" =~ ^[0-9]+$ ]] || { echo "UNKNOWN - ${libelle} : compteur de sessions non publié"; exit $UNKNOWN; }
                perfdata="'sessions'=${sessions};${seuil_warning};${seuil_critical};0"
                if [[ -n "$seuil_critical" && "$sessions" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${sessions} session(s) active(s) | ${perfdata}"; exit $CRITICAL
                elif [[ -n "$seuil_warning" && "$sessions" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${sessions} session(s) active(s) | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${sessions} session(s) active(s) | ${perfdata}"
                exit $OK
                ;;
            ha)
                reponse=$(interroger "/api/v2/monitor/system/ha-statistics"); verifier "$reponse"
                membres=$(echo "$reponse" | jq -r '.results | length // 0')
                if [[ "${membres:-0}" -eq 0 ]]; then
                    echo "UNKNOWN - ${libelle} : haute disponibilité non configurée"
                    exit $UNKNOWN
                fi
                # Un cluster amputé d'un membre ne bascule plus
                # Un membre perdu disparaît de la liste au lieu d'y figurer en défaut
                perfdata="'membres'=${membres};;;0"
                if [[ "$membres" -lt 2 ]]; then
                    echo "CRITICAL - ${libelle} : un seul membre actif dans le cluster, redondance perdue | ${perfdata}"
                    exit $CRITICAL
                fi
                echo "OK - ${libelle} : ${membres} membre(s) du cluster actifs | ${perfdata}"
                exit $OK
                ;;
            vpn)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                reponse=$(interroger "/api/v2/monitor/vpn/ipsec"); verifier "$reponse"
                total=$(echo "$reponse" | jq -r '.results | length // 0')
                [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun tunnel IPsec déclaré"; exit $UNKNOWN; }
                bas=$(echo "$reponse" | jq -r '[.results[]? | select(any(.proxyid[]?; .status != "up"))] | length')
                noms=$(echo "$reponse" | jq -r '[.results[]? | select(any(.proxyid[]?; .status != "up")) | .name] | join(" ")' | cut -c1-140)
                perfdata="'tunnels_bas'=${bas:-0};${seuil_warning};${seuil_critical};0 'tunnels'=${total};;;0"

                if [[ "${bas:-0}" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${bas}/${total} tunnel(s) VPN descendu(s) — ${noms} | ${perfdata}"; exit $CRITICAL
                elif [[ "${bas:-0}" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${bas}/${total} tunnel(s) VPN descendu(s) — ${noms} | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${total} tunnel(s) VPN montés | ${perfdata}"
                exit $OK
                ;;
            licence)
                [[ -z "$seuil_warning"  ]] && seuil_warning=30
                [[ -z "$seuil_critical" ]] && seuil_critical=7
                reponse=$(interroger "/api/v2/monitor/license/status"); verifier "$reponse"
                # Les abonnements exposent leur date d'expiration en epoch
                mini=$(echo "$reponse" | jq -r '[.results | to_entries[] | .value.expires // empty] | min // empty')
                [[ -z "$mini" ]] && { echo "UNKNOWN - ${libelle} : aucune date d'expiration publiée"; exit $UNKNOWN; }
                jours=$(( (mini - $(date +%s)) / 86400 ))
                perfdata="'jours_restants'=${jours};${seuil_warning};${seuil_critical};0"

                if [[ "$jours" -le "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : abonnement expirant dans ${jours} jour(s) | ${perfdata}"; exit $CRITICAL
                elif [[ "$jours" -le "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : abonnement expirant dans ${jours} jour(s) | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : abonnement valable encore ${jours} jour(s) | ${perfdata}"
                exit $OK
                ;;
            *) echo "UNKNOWN - Mode inconnu : ${mode} (sessions, ha, vpn, licence)"; exit $UNKNOWN ;;
        esac
        ;;

    opnsense)
        [[ -z "$secret" ]] && { echo "UNKNOWN - Secret d'API manquant (-S) pour OPNsense"; exit $UNKNOWN; }
        case "$mode" in
            sessions)
                [[ -z "$seuil_warning"  ]] && seuil_warning=80
                [[ -z "$seuil_critical" ]] && seuil_critical=90
                reponse=$(interroger "/api/diagnostics/firewall/pf_states"); verifier "$reponse"
                IFS='|' read -r sessions limite <<< "$(echo "$reponse" | jq -r '"\(.current // "")|\(.limit // "")"' 2>/dev/null)"
                [[ "$sessions" =~ ^[0-9]+$ && "$limite" =~ ^[1-9][0-9]*$ ]] || { echo "UNKNOWN - ${libelle} : table d'états non publiée"; exit $UNKNOWN; }
                taux=$(LC_ALL=C awk -v s="$sessions" -v l="$limite" 'BEGIN{ printf "%.1f", s*100/l }')
                perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'sessions'=${sessions};;;0;${limite}"
                if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
                    echo "CRITICAL - ${libelle} : ${sessions}/${limite} états (${taux}%) | ${perfdata}"; exit $CRITICAL
                elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
                    echo "WARNING - ${libelle} : ${sessions}/${limite} états (${taux}%) | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${sessions}/${limite} états (${taux}%) | ${perfdata}"
                exit $OK
                ;;
            vpn)
                reponse=$(interroger "/api/ipsec/sessions/searchPhase1"); verifier "$reponse"
                total=$(echo "$reponse" | jq -r '.rows | length // 0')
                [[ "${total:-0}" -eq 0 ]] && { echo "CRITICAL - ${libelle} : aucun tunnel IPsec monté | 'tunnels'=0;;;0"; exit $CRITICAL; }
                echo "OK - ${libelle} : ${total} tunnel(s) IPsec montés | 'tunnels'=${total};;;0"
                exit $OK
                ;;
            ha|licence)
                echo "UNKNOWN - ${libelle} : mode ${mode} non disponible sur OPNsense"
                exit $UNKNOWN
                ;;
            *) echo "UNKNOWN - Mode inconnu : ${mode} (sessions, vpn)"; exit $UNKNOWN ;;
        esac
        ;;

    *)
        echo "UNKNOWN - Famille inconnue : ${famille} (fortinet, opnsense)"
        exit $UNKNOWN
        ;;
esac
