#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_dnf_updates.sh
# Description : Vérifie les mises à jour DNF/YUM disponibles, distingue les MAJ
#               sécurité, et signale un redémarrage nécessaire. Seuls les
#               paquets réellement installables comptent en sécurité :
#               « dnf updateinfo list sec » cite aussi l'avis d'un noyau déjà
#               installé mais pas encore démarré (constaté le 2026-10-24,
#               ALSA-2026:88477), qui relève du redémarrage, pas d'une mise à
#               jour. Le redémarrage suit la règle de
#               « dnf needs-restarting -r » (noyau, glibc, systemd… installés
#               après le démarrage), évaluée par rpm -q : le greffon charge
#               tous les dépôts (57 s juste après le redémarrage quotidien du
#               2026-12-19, Process Timeout), rpm -q répond en 0,2 s.
#               Lecture seule du cache système (dnf -C), que dnf-makecache.timer
#               rafraîchit toutes les heures : avec metadata_expire=0, chaque
#               appel en ligne interroge tous les dépôts (~7 s), et un cache
#               utilisateur expiré dépasse le timeout moteur (116 s mesurées).
#               Sonde et « dnf update » root voient ainsi les mêmes données.
#               Le résultat dnf est réutilisé tant que ni ce cache ni la base
#               RPM ne changent (/var/tmp/check_dnf_updates.<uid>.resultat) :
#               seul le contrôle du redémarrage est rejoué à chaque passage.
#               Les appels dnf partagent un budget de 45 s (le moteur tue la
#               sonde à 60 s) : au-delà, le dernier résultat est conservé et
#               signalé comme tel.
# Date        : 2026-12-22
# Version     : 2.6
# Usage       : ./check_dnf_updates.sh
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Vérification manuelle des mises à jour disponibles :
#   ./check_dnf_updates.sh
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_dnf_updates.sh
#
#   --- Intégration via NRPE (exécution sur l'hôte supervisé) ---
#   Dans /etc/nagios/nrpe.cfg sur l'hôte :
#   command[check_dnf_updates]=/usr/lib/nagios/plugins/check_dnf_updates.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_dnf_updates
#
#   --- Intégration via CMA (Centreon Monitoring Agent) ---
#   Dans la configuration CMA de l'hôte, définir la commande :
#   check_dnf_updates : /usr/lib/nagios/plugins/check_dnf_updates.sh
#   Commande Centreon :
#   check_dnf_updates
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

if [[ "${1:-}" == "-h" ]]; then
    echo "Usage: $(basename "$0")"
    exit $UNKNOWN
fi

if ! command -v dnf &>/dev/null; then
    echo "UNKNOWN - dnf introuvable dans le PATH"
    exit $UNKNOWN
fi

cd / 2>/dev/null

readonly CACHE_DNF="/var/cache/dnf"
readonly AGE_MAX_CACHE=$(( 6 * 3600 ))

# expired_repos.json est réécrit par chaque chargement root des dépôts
# (makecache, dnf update) ; les repomd.xml, eux, ne bougent que si le
# dépôt amont change.
repere_cache="${CACHE_DNF}/expired_repos.json"
[[ -e "${repere_cache}" ]] || repere_cache="${CACHE_DNF}"
date_cache=$(stat -c %Y "${repere_cache}" 2>/dev/null || echo 0)
age_cache=$(( $(date +%s) - date_cache ))
if (( age_cache > AGE_MAX_CACHE )); then
    echo "UNKNOWN - Cache dnf système âgé de $(( age_cache / 3600 )) h (dnf-makecache.timer inactif ?)"
    exit $UNKNOWN
fi

# Le résultat des trois appels dnf ne dépend que du cache système et de la
# base RPM : il est réutilisé tant qu'aucun des deux ne bouge. Les relire à
# chaque passage coûte ~4 s, et plus de 60 s quand plusieurs instances
# (moteur, CMA, check_centreon_updates) tombent ensemble sur un disque saturé
# juste après le redémarrage quotidien (Process Timeout du 2026-12-01).
# rpmdb.sqlite-shm est exclu de la clé : une simple lecture le touche.
readonly VERSION_RESULTAT="2.4"
base_rpm=$(rpm -E '%_dbpath' 2>/dev/null)
cle_resultat="${VERSION_RESULTAT} ${date_cache} $(stat -c %Y "${base_rpm}/rpmdb.sqlite" "${base_rpm}/rpmdb.sqlite-wal" "${base_rpm}/Packages" 2>/dev/null | tr '\n' ' ')"
fichier_resultat="/var/tmp/check_dnf_updates.$(id -u).resultat"

readonly BUDGET_DNF=45

# Lance dnf dans ce qui reste du budget ; 124 (code de timeout) s'il est épuisé.
dnf_borne() {
    local reste=$(( BUDGET_DNF - SECONDS ))
    (( reste > 0 )) || return 124
    timeout "${reste}" dnf "$@"
}

# Charge mises_a_jour, paquets_securite et avis_securite depuis le fichier de résultat.
lire_resultat() {
    mises_a_jour=$(awk '$1 == "M" {print $2}' "${fichier_resultat}")
    paquets_securite=$(awk '$1 == "S" {print $2}' "${fichier_resultat}")
    avis_securite=$(awk '$1 == "A" {print $2}' "${fichier_resultat}")
}

mises_a_jour=""
paquets_securite=""
avis_securite=""
mention=""
if [[ -f "${fichier_resultat}" && -O "${fichier_resultat}" && "$(head -1 "${fichier_resultat}")" == "${cle_resultat}" ]]; then
    lire_resultat
else
    trop_lent=0
    # Paquets installables, au format nom.arch.
    liste_maj=$(dnf_borne -C list --upgrades -q 2>/dev/null)
    code=$?
    if (( code == 124 )); then
        trop_lent=1
    elif (( code != 0 )); then
        echo "UNKNOWN - Lecture du cache dnf système impossible (dnf -C list --upgrades)"
        exit $UNKNOWN
    fi

    if (( ! trop_lent )); then
        mises_a_jour=$(awk 'NF >= 3 && $1 ~ /\./ && $1 != "Available" {print $1}' <<< "${liste_maj}" | sort -u)
        # « Security: … installed security update » n'est qu'une information sur
        # le noyau actif, pas une MAJ. Code 100 = mises à jour présentes.
        liste_securite=$(dnf_borne -C check-update --security -q 2>/dev/null)
        (( $? == 124 )) && trop_lent=1
        paquets_securite=$(awk 'NF >= 3 && $1 ~ /\./ && $1 != "Security:" {print $1}' <<< "${liste_securite}" | sort -u)
    fi

    # Avis de sécurité correspondant aux paquets installables uniquement
    # (3e colonne = nom-version-release.arch, comparée au nom de chaque paquet).
    if (( ! trop_lent )) && [[ -n "${paquets_securite}" ]]; then
        liste_avis=$(dnf_borne -C updateinfo list sec -q 2>/dev/null)
        (( $? == 124 )) && trop_lent=1
        avis_securite=$(awk -v liste="${paquets_securite}" '
            BEGIN { n = split(liste, p, "\n"); for (i = 1; i <= n; i++) { split(p[i], np, "."); nom[np[1]] = 1 } }
            NF >= 3 { nevra = $3; sub(/-[^-]+-[^-]+$/, "", nevra); if (nevra in nom) print $1 }' <<< "${liste_avis}" | sort -u)
    fi

    if (( trop_lent )); then
        if [[ -f "${fichier_resultat}" && -O "${fichier_resultat}" ]]; then
            lire_resultat
            mention=" (résultat dnf du $(date -r "${fichier_resultat}" '+%d/%m %H:%M') : cache dnf trop lent à relire)"
        else
            echo "UNKNOWN - dnf n'a pas relu son cache en ${BUDGET_DNF} s (disque saturé après démarrage ?)"
            exit $UNKNOWN
        fi
    elif fichier_temp=$(mktemp "${fichier_resultat}.XXXXXX" 2>/dev/null); then
        trap 'rm -f "${fichier_temp}"' EXIT
        {
            echo "${cle_resultat}"
            [[ -n "${mises_a_jour}" ]] && sed 's/^/M /' <<< "${mises_a_jour}"
            [[ -n "${paquets_securite}" ]] && sed 's/^/S /' <<< "${paquets_securite}"
            [[ -n "${avis_securite}" ]] && sed 's/^/A /' <<< "${avis_securite}"
        } > "${fichier_temp}"
        mv -f "${fichier_temp}" "${fichier_resultat}" 2>/dev/null || rm -f "${fichier_temp}"
    fi
fi

# Redémarrage nécessaire : un paquet de la liste NEED_REBOOT du greffon
# needs-restarting (complétée par needs-restarting.d) installé après le
# démarrage. Date de démarrage prise comme lui : UnitsLoadStartTimestamp,
# à défaut btime du noyau.
paquets_redemarrage=(kernel kernel-core kernel-rt glibc linux-firmware systemd dbus dbus-broker dbus-daemon microcode_ctl)
for conf in /etc/dnf/plugins/needs-restarting.d/*.conf; do
    [[ -r "${conf}" ]] || continue
    while read -r paquet; do
        [[ -n "${paquet}" && "${paquet}" != \#* ]] && paquets_redemarrage+=("${paquet}")
    done < "${conf}"
done
date_demarrage=$(timeout 10 systemctl show -P UnitsLoadStartTimestamp --timestamp=unix 2>/dev/null)
date_demarrage=${date_demarrage#@}
[[ "${date_demarrage}" =~ ^[0-9]+$ ]] || date_demarrage=$(awk '$1 == "btime" {print $2}' /proc/stat)

redemarrage=0
detail_redemarrage=""
paquets_recents=$(rpm -q --qf '%{NAME} %{INSTALLTIME}\n' "${paquets_redemarrage[@]}" 2>/dev/null \
    | awk -v boot="${date_demarrage:-0}" 'NF == 2 && $2 ~ /^[0-9]+$/ && $2 > boot {print $1}' | sort -u)
if [[ -n "${paquets_recents}" ]]; then
    redemarrage=1
    noyau_actif=$(uname -r)
    noyau_installe=$(rpm -q --last kernel-core 2>/dev/null | awk 'NR==1 {sub(/^kernel-core-/, "", $1); print $1}')
    if [[ -n "${noyau_installe}" && "${noyau_installe}" != "${noyau_actif}" ]]; then
        detail_redemarrage="redémarrage nécessaire (noyau ${noyau_installe} installé, ${noyau_actif} actif)"
    else
        detail_redemarrage="redémarrage nécessaire (mis à jour depuis le démarrage : $(tr '\n' ' ' <<< "${paquets_recents}" | sed 's/ $//'))"
    fi
fi

nb_total=$([[ -z "${mises_a_jour}" ]] && echo 0 || echo "${mises_a_jour}" | wc -l)
nb_securite=$([[ -z "${paquets_securite}" ]] && echo 0 || echo "${paquets_securite}" | wc -l)

perfdata="'updates'=${nb_total};;;0 'security'=${nb_securite};;;0 'reboot'=${redemarrage};1;;0;1"

if (( nb_total == 0 && redemarrage == 0 )); then
    echo "OK - Le système est à jour${mention} | ${perfdata}"
    exit $OK
fi

if (( nb_total == 0 )); then
    echo "WARNING - Aucune mise à jour en attente / ${detail_redemarrage}${mention} | ${perfdata}"
    exit $WARNING
fi

suffixe=""
(( redemarrage == 1 )) && suffixe=" / ${detail_redemarrage}"

if (( nb_securite > 0 )); then
    echo "CRITICAL - ${nb_total} mise(s) à jour disponible(s) dont ${nb_securite} de sécurité : $(echo "${paquets_securite}" | tr '\n' ' ')${avis_securite:+(${avis_securite//$'\n'/ })}${suffixe}${mention} | ${perfdata}"
    echo "${mises_a_jour}"
    exit $CRITICAL
fi

echo "WARNING - ${nb_total} mise(s) à jour disponible(s) (aucune de sécurité) : $(echo "${mises_a_jour}" | tr '\n' ' ')${suffixe}${mention} | ${perfdata}"
exit $WARNING
