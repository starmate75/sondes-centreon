#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_entetes_http.sh
# Description : Vérifie la présence des en-têtes de sécurité HTTP d'un site et
#               signale ceux qui divulguent des informations sur le serveur
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_entetes_http.sh -u <url> [-m <securite|divulgation>]
#               [-r <entetes_requis>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# En-têtes attendus sur un site correctement durci
readonly REQUIS_DEFAUT="strict-transport-security,x-content-type-options,x-frame-options,content-security-policy,referrer-policy"

url=""
mode="securite"
entetes_requis=""
seuil_warning=1
seuil_critical=3
libelle=""
ignorer_certificat=0
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -u <url> [options]

  -u  URL à tester (obligatoire)
  -m  Mode :
        securite    en-têtes de sécurité absents (défaut)
        divulgation en-têtes révélant le logiciel et sa version
  -r  Liste d'en-têtes requis, séparés par des virgules
      (défaut : ${REQUIS_DEFAUT})
  -w  Seuil warning en nombre d'en-têtes manquants (défaut 1)
  -c  Seuil critical (défaut 3)
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 15)
AIDE
}

while getopts "u:m:r:w:c:l:t:kh" opt; do
    case $opt in
        u) url="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        r) entetes_requis="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$url" ]] && { echo "UNKNOWN - URL manquante (-u)"; exit $UNKNOWN; }
[[ -z "$entetes_requis" ]] && entetes_requis="$REQUIS_DEFAUT"
[[ -z "$libelle" ]] && libelle="En-têtes ${url}"

arguments=(-s -S -I -L --max-time "$delai")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

entetes=$(curl "${arguments[@]}" "$url" 2>&1)
if [[ $? -ne 0 ]] || [[ -z "$entetes" ]]; then
    echo "CRITICAL - ${libelle} : site injoignable"
    exit $CRITICAL
fi
# Les en-têtes sont comparés en minuscules, la casse n'est pas normative en HTTP
entetes_minuscules=$(echo "$entetes" | tr '[:upper:]' '[:lower:]')

if [[ "$mode" == "divulgation" ]]; then
    bavards=""
    while IFS= read -r ligne; do
        [[ -z "$ligne" ]] && continue
        nom=$(echo "$ligne" | cut -d: -f1)
        valeur=$(echo "$ligne" | cut -d: -f2- | sed 's/^ *//' | cut -c1-40)
        # Un numéro de version dans l'en-tête facilite le ciblage d'exploits connus
        if echo "$valeur" | grep -qE '[0-9]+\.[0-9]+'; then
            bavards+="${nom}=${valeur} / "
        fi
    done <<< "$(echo "$entetes_minuscules" | grep -E '^(server|x-powered-by|x-aspnet-version|x-generator):')"

    nombre=$(echo "$bavards" | grep -o ';' | wc -l)
    perfdata="'entetes_bavards'=${nombre};${seuil_warning};${seuil_critical};0"
    if [[ "$nombre" -ge "$seuil_critical" ]]; then
        echo "CRITICAL - ${libelle} : ${nombre} en-tête(s) divulguent une version — ${bavards% / } | ${perfdata}"; exit $CRITICAL
    elif [[ "$nombre" -ge "$seuil_warning" ]]; then
        echo "WARNING - ${libelle} : ${nombre} en-tête(s) divulguent une version — ${bavards% / } | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : aucun en-tête ne divulgue de version | ${perfdata}"
    exit $OK
fi

manquants=""
presents=0
IFS=',' read -ra liste <<< "$entetes_requis"
for entete in "${liste[@]}"; do
    entete=$(echo "$entete" | tr '[:upper:]' '[:lower:]' | tr -d ' ')
    [[ -z "$entete" ]] && continue
    if echo "$entetes_minuscules" | grep -qE "^${entete}:"; then
        presents=$((presents + 1))
    else
        manquants+="${entete} "
    fi
done

nombre=$(echo "$manquants" | wc -w)
total=$((presents + nombre))
perfdata="'entetes_manquants'=${nombre};${seuil_warning};${seuil_critical};0 'entetes_presents'=${presents};;;0;${total}"

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre}/${total} en-tête(s) de sécurité absent(s) — ${manquants}| ${perfdata}"; exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre}/${total} en-tête(s) de sécurité absent(s) — ${manquants}| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : les ${total} en-têtes de sécurité attendus sont présents | ${perfdata}"
exit $OK
