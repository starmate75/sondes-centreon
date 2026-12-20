#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_imprimante_ipp.sh
# Description : Surveille une imprimante par le protocole IPP, sans SNMP :
#               niveaux des consommables, état de l'imprimante, causes de
#               blocage et file d'attente. Équivalent NRPE de check_imprimante_snmp
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_imprimante_ipp.sh -H <imprimante> -m <consommables|etat|file>
#               [-u <chemin_ipp>] [-f <regex_consommable>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
mode="consommables"
chemin_ipp="/ipp/print"
filtre=""
seuil_warning=""
seuil_critical=""
libelle=""
delai=15

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <imprimante> [options]

  -H  Adresse de l'imprimante (obligatoire)
  -m  Mode :
        consommables niveau du consommable le plus bas, en % (défaut)
        etat         état de l'imprimante et causes de blocage
        file         nombre de travaux en attente
  -u  Chemin IPP (défaut /ipp/print)
  -f  Ne considérer que les consommables dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 15)

Prérequis : ipptool (paquet cups-ipp-utils). Aucune dépendance SNMP.
AIDE
}

while getopts "H:m:u:f:w:c:l:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        u) chemin_ipp="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Imprimante manquante (-H)"; exit $UNKNOWN; }
command -v ipptool >/dev/null 2>&1 || { echo "UNKNOWN - ipptool introuvable (paquet cups-ipp-utils)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="Imprimante ${hote}"

requete=$(mktemp) || { echo "UNKNOWN - Fichier temporaire impossible"; exit $UNKNOWN; }
trap 'rm -f "$requete"' EXIT

cat > "$requete" <<'IPP'
{
    OPERATION Get-Printer-Attributes
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language en
    ATTR uri printer-uri $uri
    DISPLAY printer-state
    DISPLAY printer-state-reasons
    DISPLAY marker-names
    DISPLAY marker-levels
    DISPLAY printer-is-accepting-jobs
    DISPLAY queued-job-count
}
IPP

sortie=$(timeout "$delai" ipptool -t "ipp://${hote}${chemin_ipp}" "$requete" 2>&1)
code=$?

if [[ $code -eq 124 ]]; then
    echo "CRITICAL - ${libelle} : délai de ${delai}s dépassé"; exit $CRITICAL
fi
if [[ $code -ne 0 ]] || echo "$sortie" | grep -q '\[FAIL\]'; then
    detail=$(echo "$sortie" | grep -iE 'unable|refused|timed out|not-found' | head -1 | cut -c1-120)
    echo "CRITICAL - ${libelle} : injoignable en IPP (${detail:-aucune réponse})"
    exit $CRITICAL
fi

# Extrait la valeur d'un attribut IPP de la sortie d'ipptool
attribut() {
    echo "$sortie" | grep -m1 -E "^[[:space:]]*$1 " | sed -E 's/^[^=]*= *//'
}

case "$mode" in
    consommables)
        [[ -z "$seuil_warning"  ]] && seuil_warning=20
        [[ -z "$seuil_critical" ]] && seuil_critical=10
        noms=$(attribut "marker-names")
        niveaux=$(attribut "marker-levels")
        [[ -z "$niveaux" ]] && { echo "UNKNOWN - ${libelle} : l'imprimante ne publie pas de niveaux de consommables en IPP"; exit $UNKNOWN; }

        resultat=$(awk -v noms="$noms" -v niveaux="$niveaux" -v filtre="$filtre" '
            BEGIN {
                nb_noms = split(noms, tableau_noms, ",")
                nb_niveaux = split(niveaux, tableau_niveaux, ",")
                for (i = 1; i <= nb_niveaux; i++) {
                    nom = (i <= nb_noms) ? tableau_noms[i] : ("consommable" i)
                    gsub(/^[ \t]+|[ \t]+$/, "", nom)
                    niveau = tableau_niveaux[i]
                    gsub(/[^0-9-]/, "", niveau)
                    if (filtre != "" && nom !~ filtre) continue
                    # -1 et -2 signalent un niveau inconnu ou non mesurable
                    if (niveau < 0) continue
                    n++
                    perfdata = perfdata "'"'"'" nom "'"'"'=" niveau "%;;;0;100 "
                    if (n == 1 || niveau < mini) { mini = niveau; nom_mini = nom }
                }
                printf "%d|%s|%s|%s", n+0, mini, nom_mini, perfdata
            }')
        IFS='|' read -r nombre mini nom_mini perfdata_niveaux <<< "$resultat"

        [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun consommable mesurable"; exit $UNKNOWN; }
        perfdata="'niveau_min'=${mini}%;${seuil_warning};${seuil_critical};0;100 ${perfdata_niveaux}"

        # Un niveau BAS est le signal d'alerte
        if [[ "$mini" -le "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${nom_mini} à ${mini}% | ${perfdata}"; exit $CRITICAL
        elif [[ "$mini" -le "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${nom_mini} à ${mini}% | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} consommable(s), plus bas ${nom_mini} à ${mini}% | ${perfdata}"
        exit $OK
        ;;

    etat)
        etat=$(attribut "printer-state")
        raisons=$(attribut "printer-state-reasons")
        accepte=$(attribut "printer-is-accepting-jobs")
        [[ -z "$etat" ]] && { echo "UNKNOWN - ${libelle} : état non publié en IPP"; exit $UNKNOWN; }

        etat_propre=$(echo "$etat" | sed -E 's/.*\) *= *//; s/^ *//')
        perfdata="'accepte_travaux'=$([[ "$accepte" == *true* ]] && echo 1 || echo 0);;;0;1"

        # « stopped » signale un bourrage, un capot ouvert ou un consommable vide
        if echo "$etat_propre" | grep -qi 'stopped'; then
            echo "CRITICAL - ${libelle} : imprimante arrêtée (${raisons:-cause inconnue}) | ${perfdata}"
            exit $CRITICAL
        fi
        if [[ -n "$raisons" ]] && ! echo "$raisons" | grep -qiE 'none'; then
            echo "WARNING - ${libelle} : ${etat_propre} — ${raisons} | ${perfdata}"
            exit $WARNING
        fi
        if [[ "$accepte" == *false* ]]; then
            echo "WARNING - ${libelle} : ${etat_propre} mais n'accepte plus de travaux | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${etat_propre}, aucune anomalie signalée | ${perfdata}"
        exit $OK
        ;;

    file)
        [[ -z "$seuil_warning"  ]] && seuil_warning=10
        [[ -z "$seuil_critical" ]] && seuil_critical=30
        travaux=$(attribut "queued-job-count")
        travaux=${travaux//[^0-9]/}
        [[ -z "$travaux" ]] && { echo "UNKNOWN - ${libelle} : file d'attente non publiée en IPP"; exit $UNKNOWN; }

        perfdata="'travaux_en_attente'=${travaux};${seuil_warning};${seuil_critical};0"
        if [[ "$travaux" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${travaux} travail/travaux en attente | ${perfdata}"; exit $CRITICAL
        elif [[ "$travaux" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${travaux} travail/travaux en attente | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${travaux} travail/travaux en attente | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (consommables, etat, file)"
        exit $UNKNOWN
        ;;
esac
