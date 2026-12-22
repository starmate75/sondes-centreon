#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_expiration_comptes.sh
# Description : Surveille le cycle de vie des comptes locaux : mots de passe
#               proches de l'expiration, comptes expirés encore actifs, comptes
#               sans mot de passe et comptes dormants
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_expiration_comptes.sh -m <expiration|expires|sans_mdp|dormants>
#               [-E <regex_exclusion>] [-j <jours>] [-w <warn>] [-c <crit>]
#               [-l <libelle>] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly UID_MINIMAL=1000

mode="expiration"
exclusion=""
jours=30
seuil_warning=1
seuil_critical=5
libelle="Comptes locaux"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        expiration mots de passe expirant dans moins de -j jours (défaut)
        expires    comptes dont le mot de passe a déjà expiré
        sans_mdp   comptes sans mot de passe défini
        dormants   comptes jamais utilisés depuis plus de -j jours
  -E  Exclure les comptes dont le nom correspond à cette regex
  -j  Horizon en jours (défaut 30)
  -w  Seuil warning (défaut 1)
  -c  Seuil critical (défaut 5)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Les modes expiration, expires et sans_mdp lisent /etc/shadow : droits root requis.
Seuls les comptes d'UID >= ${UID_MINIMAL} et disposant d'un shell de connexion sont analysés.
AIDE
}

while getopts "m:E:j:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        j) jours="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

# Comptes humains : UID au-dessus du seuil et shell permettant de se connecter
comptes=$(awk -F: -v mini="$UID_MINIMAL" -v exclusion="$exclusion" '
    $3 >= mini && $7 !~ /(nologin|false|sync|shutdown|halt)$/ {
        if (exclusion != "" && $1 ~ exclusion) next
        print $1
    }' /etc/passwd 2>/dev/null)

[[ -z "$comptes" ]] && { echo "OK - ${libelle} : aucun compte utilisateur à analyser | 'comptes'=0;;;0"; exit $OK; }
total=$(echo "$comptes" | grep -c .)

if [[ "$mode" == "dormants" ]]; then
    outil_lastlog=$(command -v lastlog || command -v lastlog2) || { echo "UNKNOWN - lastlog et lastlog2 introuvables"; exit $UNKNOWN; }
    illisibles=""
    concernes=""
    while IFS= read -r compte; do
        [[ -z "$compte" ]] && continue
        ligne=$(LC_ALL=C timeout "$delai" "$outil_lastlog" -u "$compte" 2>/dev/null | tail -1)
        if echo "$ligne" | grep -qi 'never logged in'; then
            concernes+="${compte}(jamais) "
            continue
        fi
        date_connexion=$(echo "$ligne" | awk '{ for (i=4; i<=NF; i++) printf "%s ", $i; print "" }')
        horodatage=$(date -d "$date_connexion" +%s 2>/dev/null)
        [[ -z "${date_connexion// /}" || -z "$horodatage" ]] && { illisibles+="${compte} "; continue; }
        anciennete=$(( ($(date +%s) - horodatage) / 86400 ))
        [[ "$anciennete" -ge "$jours" ]] && concernes+="${compte}(${anciennete}j) "
    done <<< "$comptes"
    [[ -z "$concernes" && -n "$illisibles" ]] && { echo "UNKNOWN - ${libelle} : dernière connexion illisible pour ${illisibles% }"; exit $UNKNOWN; }
    sujet="compte(s) inutilisé(s) depuis plus de ${jours} jours"
    metrique="comptes_dormants"
else
    [[ ! -r /etc/shadow ]] && { echo "UNKNOWN - ${libelle} : /etc/shadow illisible (droits root nécessaires)"; exit $UNKNOWN; }
    aujourdhui=$(( $(date +%s) / 86400 ))
    concernes=""

    while IFS= read -r compte; do
        [[ -z "$compte" ]] && continue
        ligne=$(grep -m1 "^${compte}:" /etc/shadow 2>/dev/null)
        [[ -z "$ligne" ]] && continue
        empreinte=$(echo "$ligne" | cut -d: -f2)
        dernier_changement=$(echo "$ligne" | cut -d: -f3)
        duree_vie=$(echo "$ligne" | cut -d: -f5)

        case "$mode" in
            sans_mdp)
                # Un champ vide autorise la connexion sans mot de passe
                [[ -z "$empreinte" ]] && concernes+="${compte} "
                ;;
            expiration|expires)
                [[ -z "$duree_vie" || "$duree_vie" -le 0 || "$duree_vie" -ge 99999 ]] && continue
                [[ -z "$dernier_changement" || "$dernier_changement" -eq 0 ]] && continue
                echeance=$(( dernier_changement + duree_vie ))
                restants=$(( echeance - aujourdhui ))
                if [[ "$mode" == "expires" ]]; then
                    [[ "$restants" -lt 0 ]] && concernes+="${compte}(${restants#-}j) "
                else
                    [[ "$restants" -ge 0 && "$restants" -le "$jours" ]] && concernes+="${compte}(${restants}j) "
                fi
                ;;
        esac
    done <<< "$comptes"

    case "$mode" in
        sans_mdp)   sujet="compte(s) sans mot de passe";                             metrique="comptes_sans_mdp" ;;
        expires)    sujet="compte(s) dont le mot de passe a expiré";                 metrique="comptes_expires" ;;
        expiration) sujet="compte(s) dont le mot de passe expire sous ${jours} jours"; metrique="comptes_a_renouveler" ;;
        *) echo "UNKNOWN - Mode inconnu : ${mode} (expiration, expires, sans_mdp, dormants)"; exit $UNKNOWN ;;
    esac
fi

nombre=$(echo "$concernes" | wc -w)
perfdata="'${metrique}'=${nombre};${seuil_warning};${seuil_critical};0 'comptes'=${total};;;0"
apercu=$(echo "$concernes" | cut -c1-150)

if [[ "$nombre" -ge "$seuil_critical" ]]; then
    echo "CRITICAL - ${libelle} : ${nombre} ${sujet} — ${apercu}| ${perfdata}"; exit $CRITICAL
elif [[ "$nombre" -ge "$seuil_warning" ]]; then
    echo "WARNING - ${libelle} : ${nombre} ${sujet} — ${apercu}| ${perfdata}"; exit $WARNING
fi
echo "OK - ${libelle} : aucun ${sujet}, sur ${total} compte(s) | ${perfdata}"
exit $OK
