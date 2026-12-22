#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_raid_controleur.sh
# Description : Interroge un contrôleur RAID matériel (storcli, perccli, megacli,
#               arcconf) depuis le serveur : état des grappes, disques en panne,
#               batterie de cache et reconstruction en cours
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_raid_controleur.sh -m <grappes|disques|batterie|reconstruction>
#               [-b <binaire>] [-C <controleur>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

mode="grappes"
binaire=""
controleur="ALL"
seuil_warning=""
seuil_critical=""
libelle="Contrôleur RAID"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        grappes        grappes dégradées ou hors service (défaut)
        disques        disques physiques en panne ou prédictifs de panne
        batterie       état de la batterie ou du condensateur de cache
        reconstruction reconstruction ou copyback en cours
  -b  Chemin du binaire (sinon storcli64, storcli, perccli64, perccli, megacli)
  -C  Contrôleur ciblé (défaut ALL)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Nécessite les droits root. À exécuter sur le serveur via NRPE ou l'agent CMA.
AIDE
}

while getopts "m:b:C:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        b) binaire="$OPTARG" ;;
        C) controleur="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

if [[ -z "$binaire" ]]; then
    for candidat in storcli64 storcli perccli64 perccli megacli MegaCli64 arcconf; do
        chemin=$(command -v "$candidat" 2>/dev/null)
        [[ -z "$chemin" && -x "/opt/MegaRAID/storcli/${candidat}" ]] && chemin="/opt/MegaRAID/storcli/${candidat}"
        [[ -n "$chemin" ]] && { binaire="$chemin"; break; }
    done
fi
[[ -z "$binaire" ]] && { echo "UNKNOWN - Aucun outil de contrôleur RAID trouvé (storcli, perccli, megacli, arcconf)"; exit $UNKNOWN; }

# storcli et perccli partagent la même grammaire ; megacli et arcconf diffèrent
famille="storcli"
case "$(basename "$binaire")" in
    megacli|MegaCli64) famille="megacli" ;;
    arcconf)           famille="arcconf" ;;
esac

executer() {
    timeout "$delai" "$binaire" "$@" 2>&1
}

verifier_droits() {
    if echo "$1" | grep -qiE 'permission denied|must be run as root|operation not permitted'; then
        echo "UNKNOWN - ${libelle} : droits root nécessaires"
        exit $UNKNOWN
    fi
}

case "$famille" in
    storcli)
        case "$mode" in
            grappes)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                sortie=$(executer "/c${controleur}/vall" show)
                verifier_droits "$sortie"
                lignes=$(echo "$sortie" | grep -E '^[0-9]+/[0-9]+ ')
                [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucune grappe trouvée"; exit $UNKNOWN; }

                total=$(echo "$lignes" | grep -c .)
                # État attendu : Optl (optimal). Dgrd, Pdgd, OfLn signalent une dégradation
                degradees=$(echo "$lignes" | awk '$3 != "Optl" { n++ } END { print n+0 }')
                noms=$(echo "$lignes" | awk '$3 != "Optl" { print $1 "(" $3 ")" }' | paste -sd' ' -)
                perfdata="'grappes_degradees'=${degradees};${seuil_warning};${seuil_critical};0 'grappes'=${total};;;0"

                if [[ "$degradees" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${degradees}/${total} grappe(s) dégradée(s) : ${noms} | ${perfdata}"; exit $CRITICAL
                elif [[ "$degradees" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${degradees}/${total} grappe(s) dégradée(s) : ${noms} | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${total} grappe(s), toutes optimales | ${perfdata}"
                exit $OK
                ;;

            disques)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                sortie=$(executer "/c${controleur}/eall/sall" show)
                verifier_droits "$sortie"
                lignes=$(echo "$sortie" | grep -E '^[0-9]+:[0-9]+ ')
                [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun disque physique trouvé"; exit $UNKNOWN; }

                total=$(echo "$lignes" | grep -c .)
                # Onln et GHS/DHS sont sains ; UGood est libre ; le reste est suspect
                en_defaut=$(echo "$lignes" | awk '$3 !~ /^(Onln|GHS|DHS|UGood|JBOD)$/ { n++ } END { print n+0 }')
                noms=$(echo "$lignes" | awk '$3 !~ /^(Onln|GHS|DHS|UGood|JBOD)$/ { print $1 "(" $3 ")" }' | paste -sd' ' -)
                secours=$(echo "$lignes" | awk '$3 ~ /^(GHS|DHS)$/ { n++ } END { print n+0 }')
                perfdata="'disques_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'disques'=${total};;;0 'disques_secours'=${secours};;;0"

                if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${en_defaut}/${total} disque(s) en défaut : ${noms} | ${perfdata}"; exit $CRITICAL
                elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
                    echo "WARNING - ${libelle} : ${en_defaut}/${total} disque(s) en défaut : ${noms} | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${total} disque(s) sains, ${secours} de secours | ${perfdata}"
                exit $OK
                ;;

            batterie)
                sortie=$(executer "/c${controleur}/bbu" show all)
                verifier_droits "$sortie"
                if echo "$sortie" | grep -qiE 'no bbu|not present|does not exist'; then
                    echo "UNKNOWN - ${libelle} : aucune batterie de cache sur ce contrôleur"
                    exit $UNKNOWN
                fi
                etat=$(echo "$sortie" | grep -iE '^Battery State|Status' | head -1 | sed -E 's/.*= *//; s/^ *//')
                charge=$(echo "$sortie" | grep -iE 'Capacitance|Full Charge' | head -1 | grep -oE '[0-9]+' | head -1)
                perfdata="'batterie_ok'=$(echo "$etat" | grep -qiE 'optimal|healthy|good' && echo 1 || echo 0);;;0;1"
                [[ -n "$charge" ]] && perfdata+=" 'charge'=${charge}%;;;0;100"

                # Une batterie morte fait basculer le cache en write-through : chute de performance
                if echo "$etat" | grep -qiE 'optimal|healthy|good'; then
                    echo "OK - ${libelle} : batterie de cache ${etat} | ${perfdata}"
                    exit $OK
                fi
                echo "CRITICAL - ${libelle} : batterie de cache en état ${etat:-inconnu}, cache probablement désactivé | ${perfdata}"
                exit $CRITICAL
                ;;

            reconstruction)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=101
                sortie=$(executer "/c${controleur}/eall/sall" show rebuild)
                verifier_droits "$sortie"
                lignes=$(echo "$sortie" | grep -E '^/c[0-9]+.*(Rebuild|Not in progress)' )
                en_cours=$(echo "$sortie" | grep -icE 'in progress')
                progression=$(echo "$sortie" | grep -oE '[0-9]+(\.[0-9]+)?%' | head -1 | tr -d '%')
                perfdata="'reconstructions'=${en_cours};${seuil_warning};${seuil_critical};0"
                [[ -n "$progression" ]] && perfdata+=" 'progression'=${progression}%;;;0;100"

                if [[ "$en_cours" -gt 0 ]]; then
                    echo "WARNING - ${libelle} : ${en_cours} reconstruction(s) en cours${progression:+ (${progression}%)} | ${perfdata}"
                    exit $WARNING
                fi
                echo "OK - ${libelle} : aucune reconstruction en cours | ${perfdata}"
                exit $OK
                ;;

            *)
                echo "UNKNOWN - Mode inconnu : ${mode} (grappes, disques, batterie, reconstruction)"
                exit $UNKNOWN
                ;;
        esac
        ;;

    megacli)
        case "$mode" in
            grappes)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                sortie=$(executer -LDInfo -Lall -aALL)
                verifier_droits "$sortie"
                total=$(echo "$sortie" | grep -c 'Virtual Drive:')
                [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune grappe trouvée"; exit $UNKNOWN; }
                degradees=$(echo "$sortie" | grep -ciE 'State *: *(Degraded|Offline|Partially Degraded)')
                perfdata="'grappes_degradees'=${degradees};${seuil_warning};${seuil_critical};0 'grappes'=${total};;;0"

                if [[ "$degradees" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${degradees}/${total} grappe(s) dégradée(s) | ${perfdata}"; exit $CRITICAL
                fi
                echo "OK - ${libelle} : ${total} grappe(s), toutes optimales | ${perfdata}"
                exit $OK
                ;;
            disques)
                [[ -z "$seuil_warning"  ]] && seuil_warning=1
                [[ -z "$seuil_critical" ]] && seuil_critical=1
                sortie=$(executer -PDList -aALL)
                verifier_droits "$sortie"
                total=$(echo "$sortie" | grep -c 'Slot Number:')
                [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun disque trouvé"; exit $UNKNOWN; }
                en_defaut=$(echo "$sortie" | grep -ciE 'Firmware state: *(Failed|Unconfigured\(bad\))')
                predictifs=$(echo "$sortie" | grep -iE 'Predictive Failure Count' | awk -F: '$2+0 > 0 { n++ } END { print n+0 }')
                perfdata="'disques_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'disques'=${total};;;0 'pannes_predites'=${predictifs};;;0"

                if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
                    echo "CRITICAL - ${libelle} : ${en_defaut}/${total} disque(s) en panne | ${perfdata}"; exit $CRITICAL
                fi
                if [[ "$predictifs" -gt 0 ]]; then
                    echo "WARNING - ${libelle} : ${predictifs} disque(s) annoncent une panne prochaine | ${perfdata}"; exit $WARNING
                fi
                echo "OK - ${libelle} : ${total} disque(s) sains | ${perfdata}"
                exit $OK
                ;;
            *)
                echo "UNKNOWN - Mode ${mode} non implémenté pour megacli (grappes, disques)"
                exit $UNKNOWN
                ;;
        esac
        ;;

    arcconf)
        sortie=$(executer GETCONFIG 1 AL)
        verifier_droits "$sortie"
        case "$mode" in
            grappes)
                total=$(echo "$sortie" | grep -ci 'Logical Device number')
                [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune grappe trouvée"; exit $UNKNOWN; }
                optimales=$(echo "$sortie" | grep -ciE 'Status of Logical Device *: *Optimal')
                degradees=$((total - optimales))
                perfdata="'grappes_degradees'=${degradees};1;1;0 'grappes'=${total};;;0"
                [[ "$degradees" -gt 0 ]] && { echo "CRITICAL - ${libelle} : ${degradees}/${total} grappe(s) dégradée(s) | ${perfdata}"; exit $CRITICAL; }
                echo "OK - ${libelle} : ${total} grappe(s), toutes optimales | ${perfdata}"
                exit $OK
                ;;
            disques)
                total=$(echo "$sortie" | grep -c 'Device #')
                [[ "$total" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun disque trouvé"; exit $UNKNOWN; }
                en_defaut=$(echo "$sortie" | grep -ciE 'State *: *(Failed|Missing)')
                perfdata="'disques_en_defaut'=${en_defaut};1;1;0 'disques'=${total};;;0"
                [[ "$en_defaut" -gt 0 ]] && { echo "CRITICAL - ${libelle} : ${en_defaut}/${total} disque(s) en défaut | ${perfdata}"; exit $CRITICAL; }
                echo "OK - ${libelle} : ${total} disque(s) sains | ${perfdata}"
                exit $OK
                ;;
            *)
                echo "UNKNOWN - Mode ${mode} non implémenté pour arcconf (grappes, disques)"
                exit $UNKNOWN
                ;;
        esac
        ;;
esac
