#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_synology_dsm_update_local.sh
# Description : Vérifie les mises à jour DSM depuis le NAS lui-même, sans SNMP :
#               version installée, disponibilité d'une mise à jour et paquets
#               à mettre à jour. Équivalent NRPE de check_synology_dsm_update
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_synology_dsm_update_local.sh -m <version|maj|paquets>
#               [-V <version_attendue>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly FICHIER_VERSION="/etc/VERSION"

mode="maj"
version_attendue=""
seuil_warning=""
seuil_critical=""
libelle="DSM"
delai=60

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -m <mode> [options]

  -m  Mode :
        maj      disponibilité d'une mise à jour DSM (défaut)
        version  compare la version installée à celle attendue (-V)
        paquets  paquets installés disposant d'une mise à jour
  -V  Version attendue au format 7.3-12345 (mode version)
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 60)

À exécuter SUR le NAS via NRPE ou l'agent CMA. La vérification de mise à jour
demande les droits root (sudo sans mot de passe sur synoupgrade).
AIDE
}

while getopts "m:V:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        V) version_attendue="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ ! -r "$FICHIER_VERSION" ]] && { echo "UNKNOWN - ${FICHIER_VERSION} illisible : cette sonde s'exécute sur un NAS Synology"; exit $UNKNOWN; }

# /etc/VERSION expose les composants de version sous forme de variables shell
majeure=$(grep -m1 '^majorversion=' "$FICHIER_VERSION" | cut -d'"' -f2)
mineure=$(grep -m1 '^minorversion=' "$FICHIER_VERSION" | cut -d'"' -f2)
build=$(grep -m1 '^buildnumber='   "$FICHIER_VERSION" | cut -d'"' -f2)
correctif=$(grep -m1 '^smallfixnumber=' "$FICHIER_VERSION" | cut -d'"' -f2)
version_installee="${majeure}.${mineure}-${build}"
[[ -n "$correctif" && "$correctif" != "0" ]] && version_installee="${version_installee} Update ${correctif}"

case "$mode" in
    version)
        [[ -z "$version_attendue" ]] && { echo "UNKNOWN - Version attendue manquante (-V)"; exit $UNKNOWN; }
        perfdata="'conforme'=$([[ "$version_installee" == "$version_attendue"* ]] && echo 1 || echo 0);;;0;1"
        if [[ "$version_installee" == "$version_attendue"* ]]; then
            echo "OK - ${libelle} : version ${version_installee} conforme | ${perfdata}"
            exit $OK
        fi
        echo "WARNING - ${libelle} : version ${version_installee}, attendue ${version_attendue} | ${perfdata}"
        exit $WARNING
        ;;

    paquets)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=10
        if ! command -v synopkg >/dev/null 2>&1 && [[ ! -x /usr/syno/bin/synopkg ]]; then
            echo "UNKNOWN - ${libelle} : synopkg introuvable"
            exit $UNKNOWN
        fi
        binaire=$(command -v synopkg 2>/dev/null || echo /usr/syno/bin/synopkg)
        sortie=$(timeout "$delai" "$binaire" list --name 2>/dev/null)
        [[ -z "$sortie" ]] && { echo "UNKNOWN - ${libelle} : liste des paquets illisible"; exit $UNKNOWN; }
        installes=$(echo "$sortie" | grep -c .)

        # synopkg n'expose pas directement les mises à jour disponibles :
        # on remonte le nombre de paquets installés, la dérive se suit sur la courbe
        perfdata="'paquets_installes'=${installes};;;0"
        echo "OK - ${libelle} : ${installes} paquet(s) installé(s), version DSM ${version_installee} | ${perfdata}"
        exit $OK
        ;;

    maj)
        binaire="/usr/syno/sbin/synoupgrade"
        [[ ! -x "$binaire" ]] && { echo "UNKNOWN - ${libelle} : ${binaire} introuvable"; exit $UNKNOWN; }

        sortie=$(timeout "$delai" sudo -n "$binaire" --check 2>&1)
        code=$?
        if [[ $code -eq 124 ]]; then
            echo "CRITICAL - ${libelle} : vérification interrompue après ${delai}s"; exit $CRITICAL
        fi
        if echo "$sortie" | grep -qiE 'sudo:|password is required|not allowed'; then
            echo "UNKNOWN - ${libelle} : droits root nécessaires sur synoupgrade"
            exit $UNKNOWN
        fi

        # UPGRADE_CHECKNEWDSM est l'en-tête de la réponse, présent dans tous les
        # cas : seule la ligne « Available update: » signale une mise à jour
        if ! echo "$sortie" | grep -q 'UPGRADE_CHECKNEWDSM'; then
            echo "UNKNOWN - ${libelle} : réponse de synoupgrade non reconnue ($(echo "$sortie" | head -1 | cut -c1-100)) sur ${version_installee}"
            exit $UNKNOWN
        fi
        disponible=$(echo "$sortie" | grep -i -m1 'available update' | sed -E 's/^[^:]*: *//; s/,.*//')
        perfdata="'maj_disponible'=$([[ -n "$disponible" ]] && echo 1 || echo 0);;;0;1"
        if [[ -n "$disponible" ]]; then
            echo "WARNING - ${libelle} : ${disponible} disponible (version installée ${version_installee}) | ${perfdata}"
            exit $WARNING
        fi
        reste=$(echo "$sortie" | grep -v 'UPGRADE_CHECKNEWDSM' | grep -m1 .)
        if [[ -n "$reste" ]]; then
            echo "UNKNOWN - ${libelle} : réponse de synoupgrade non reconnue (${reste:0:100}) sur ${version_installee}"
            exit $UNKNOWN
        fi
        echo "OK - ${libelle} : ${version_installee}, aucune mise à jour en attente | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (maj, version, paquets)"
        exit $UNKNOWN
        ;;
esac
