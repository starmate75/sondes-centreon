#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_synology_exposition_wan.sh
# Description : Vérifie que tout port du NAS autorisé depuis Internet reste
#               filtré (geoip ou source restreinte) et que la politique DROP
#               finale est en place. Surveille aussi les baux UPnP, dont la
#               republication par DSM réécrit les règles du pare-feu.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_synology_exposition_wan.sh -H <hote> [-p <ports>] [-U <baux>] [-I <ports_lan>]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# POURQUOI CETTE SONDE :
#
#   Vécu le 31/07/2026 : au redémarrage du routeur, DSM a republié ses baux UPnP
#   et, ce faisant, a REMPLACÉ la règle « geoip FR sur 5000,5001 » par une règle
#   ouverte à Internet entier — en y ajoutant le 6690 de Synology Drive. DSM et
#   Drive sont restés exposés au monde sans que rien ne tombe : aucun service en
#   panne, aucune alerte, la seule trace étant l'ordre des règles du pare-feu.
#
#   D'où le principe retenu ici : ne PAS se contenter de vérifier qu'une règle
#   existe pour un port, mais vérifier qu'elle FILTRE. Toute règle qui autorise
#   un port depuis 0.0.0.0/0 sans geoip ni restriction de source est traitée
#   comme une exposition mondiale, quel que soit le port.
#
#   Les baux UPnP sont remontés en parallèle : ils sont le déclencheur du
#   problème, et un bail inattendu annonce une réécriture du pare-feu.
#   Certains services ne doivent jamais sortir du LAN, même filtrés par geoip :
#   le serveur PXE (TFTP, HTTP 8069, proxyDHCP), NFS et le wiki de la maison, qui servent des images
#   et des secrets sans authentification. Un bail UPnP ou une règle ouverte à une
#   source non privée sur l’un de ces ports est donc CRITICAL (option -I).
#   Le pare-feu DSM ne se corrige QUE depuis son interface — une règle iptables
#   posée à la main ne survit pas au rechargement.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle simple :
#   ./check_synology_exposition_wan.sh -H 10.172.120.198
#
#   Avec les ports qui doivent rester joignables et les baux UPnP tolérés :
#   ./check_synology_exposition_wan.sh -H 10.172.120.198 \
#       -p 5000,5001,6690,9092,2222 -U 59232
#
#   --- Intégration Centreon ---
#   $USER1$/check_synology_exposition_wan.sh -H $HOSTADDRESS$ -p $_SERVICEPORTS$ -U $_SERVICEBAUX$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly PROGNAME=$(basename "$0")

hote=""
utilisateur="supervision"
port_ssh=22
ports_attendus=""
baux_attendus=""
# Services strictement locaux (PXE : DHCP, TFTP, HTTP 8069 ; NFS : 2049, 111, 892 ;
# wiki de la maison : 3380, fermé à Internet par décision du 30/09/2026)
ports_lan_seul="67,69,4011,8069,2049,111,892,3380"
timeout_ssh=15

usage() {
    echo "Usage: ${PROGNAME} -H <hote> [-u <user>] [-S <port>] [-p <ports>]"
    echo "       [-U <baux_upnp>] [-I <ports_lan>] [-t <timeout>] [-h]"
    echo ""
    echo "  -H  NAS Synology (obligatoire)"
    echo "  -u  Utilisateur SSH du collecteur (défaut: ${utilisateur})"
    echo "  -S  Port SSH du NAS (défaut: ${port_ssh})"
    echo "  -p  Ports qui doivent rester autorisés, séparés par des virgules"
    echo "      (leur disparition coupe l'accès distant : WARNING)"
    echo "  -U  Ports externes des baux UPnP tolérés, séparés par des virgules"
    echo "      (tout autre bail = WARNING)"
    echo "  -I  Ports qui ne doivent JAMAIS être joignables hors du LAN (défaut:"
    echo "      ${ports_lan_seul}) : bail UPnP ou règle non privée = CRITICAL"
    echo "  -t  Timeout SSH en secondes (défaut: ${timeout_ssh})"
    exit $UNKNOWN
}

while getopts "H:u:S:p:U:I:t:h" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        S) port_ssh="$OPTARG" ;;
        p) ports_attendus="$OPTARG" ;;
        U) baux_attendus="$OPTARG" ;;
        I) ports_lan_seul="$OPTARG" ;;
        t) timeout_ssh="$OPTARG" ;;
        h) usage ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "${hote}" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }

# Une macro Centreon vide laisse getopts avaler l'option suivante : « -p -U 59232 »
# donne ports_attendus="-U". On neutralise ces valeurs plutôt que de les traiter.
[[ "${ports_attendus}" == -* ]] && ports_attendus=""
[[ "${baux_attendus}" == -* ]] && baux_attendus=""
[[ "${ports_lan_seul}" == -* ]] && ports_lan_seul=""

interroger() {
    timeout 45 ssh -o ConnectTimeout="${timeout_ssh}" -o BatchMode=yes -o StrictHostKeyChecking=no \
        -p "${port_ssh}" "${utilisateur}@${hote}" "$1" 2>/dev/null
}

regles=$(interroger pare-feu)
code_ssh=$?

if [[ ${code_ssh} -ne 0 || -z "${regles}" ]]; then
    echo "UNKNOWN - Collecteur SSH indisponible sur ${hote} (code ${code_ssh})"
    exit $UNKNOWN
fi

anomalies=()
avertissements=()

# --- Règles autorisant des ports sans aucun filtrage --------------------------
# Une règle est considérée filtrée si elle porte un critère geoip ou restreint
# la source (-s). Sans l'un des deux, le port est ouvert à Internet entier.
ports_exposes=""
nb_exposees=0

while IFS= read -r regle; do
    [[ -z "${regle}" ]] && continue
    [[ "${regle}" != *"--dport"* && "${regle}" != *"--dports"* ]] && continue
    [[ "${regle}" != *"-j RETURN"* && "${regle}" != *"-j ACCEPT"* ]] && continue
    [[ "${regle}" == *"geoip"* ]] && continue
    [[ "${regle}" == *" -s "* ]] && continue

    nb_exposees=$(( nb_exposees + 1 ))
    liste=$(printf '%s\n' "${regle}" | grep -oE '\-\-dports? [0-9,:]+' | awk '{print $2}')
    ports_exposes="${ports_exposes}${ports_exposes:+ }${liste}"
done < <(printf '%s\n' "${regles}")

[[ ${nb_exposees} -gt 0 ]] && \
    anomalies+=("port(s) ouvert(s) au monde entier sans filtrage : ${ports_exposes}")

# --- Politique DROP finale ----------------------------------------------------
derniere=$(printf '%s\n' "${regles}" | tail -1)
[[ "${derniere}" != *"-j DROP"* ]] && \
    anomalies+=("la chaîne ne se termine pas par un DROP : tout est accepté par défaut")

# --- Ports qui doivent rester autorisés ---------------------------------------
# Leur disparition ne crée pas de risque mais coupe l'accès distant.
nb_ports_couverts=0

if [[ -n "${ports_attendus}" ]]; then
    IFS=',' read -ra liste_ports <<< "${ports_attendus}"
    for port in "${liste_ports[@]}"; do
        if printf '%s\n' "${regles}" | grep -qE -- "--dports? [0-9,]*\b${port}\b"; then
            nb_ports_couverts=$(( nb_ports_couverts + 1 ))
        else
            avertissements+=("port ${port} sans règle d'autorisation : accès distant coupé")
        fi
    done
fi

# --- Baux UPnP ----------------------------------------------------------------
# Le collecteur peut ne pas exposer ce mot-clé (NAS sans UPnP) : on n'échoue pas.
baux=$(interroger upnp)
nb_baux=0
baux_inattendus=()

if [[ -n "${baux}" ]]; then
    IFS=',' read -ra liste_baux <<< "${baux_attendus}"
    while IFS= read -r ligne; do
        [[ -z "${ligne}" ]] && continue
        nb_baux=$(( nb_baux + 1 ))
        detail="${ligne#bail=}"
        externe="${detail%%|*}"

        trouve="non"
        for attendu in "${liste_baux[@]}"; do
            [[ "${externe}" == "${attendu}" ]] && { trouve="oui"; break; }
        done
        [[ "${trouve}" == "non" ]] && baux_inattendus+=("${detail}")
    done < <(printf '%s\n' "${baux}" | grep '^bail=')

    [[ ${#baux_inattendus[@]} -gt 0 ]] && \
        avertissements+=("bail(s) UPnP non prévu(s) : $(printf '%s, ' "${baux_inattendus[@]}" | sed 's/, $//') — DSM a republié, vérifier le filtrage geoip")
fi

# --- Services strictement locaux (-I) -------------------------------------------
# Un bail UPnP visant l'un de ces ports (externe ou interne), ou une règle qui les
# autorise depuis une source non privée — même filtrée geoip —, les rend
# joignables depuis Internet.
if [[ -n "${ports_lan_seul}" ]]; then
    IFS=',' read -ra liste_lan <<< "${ports_lan_seul}"
    exposes_lan=()
    while IFS= read -r ligne; do
        [[ -z "${ligne}" ]] && continue
        detail="${ligne#bail=}"
        externe="${detail%%|*}"
        interne="${detail##*:}"
        for port in "${liste_lan[@]}"; do
            [[ "${externe}" == "${port}" || "${interne}" == "${port}" ]] && exposes_lan+=("bail UPnP ${detail}")
        done
    done < <(printf '%s\n' "${baux}" | grep '^bail=')
    while IFS= read -r regle; do
        [[ "${regle}" == *"--dport"* ]] || continue
        # Sources privées acceptées ; 0.0.0.0/32 = DISCOVER DHCP d'une machine sans adresse
        [[ "${regle}" =~ -s\ (192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|0\.0\.0\.0/32) ]] && continue
        [[ "${regle}" == *"-j DROP"* || "${regle}" == *"-j REJECT"* ]] && continue
        liste=$(printf '%s\n' "${regle}" | grep -oE '\-\-dports? [0-9,:]+' | awk '{print $2}')
        for port in "${liste_lan[@]}"; do
            printf '%s\n' "${liste}" | tr ',' '\n' | grep -qx "${port}" && exposes_lan+=("règle ${regle}")
        done
    done <<< "${regles}"
    [[ ${#exposes_lan[@]} -gt 0 ]] && \
        anomalies+=("service réservé au LAN joignable depuis Internet : $(printf '%s, ' "${exposes_lan[@]}" | sed 's/, $//')")
fi

# --- Verdict ------------------------------------------------------------------
nb_anomalies=${#anomalies[@]}
nb_avertissements=${#avertissements[@]}
perfdata="'regles_non_filtrees'=${nb_exposees};;1;0; 'baux_upnp'=${nb_baux};;;0; 'ports_couverts'=${nb_ports_couverts};;;0;"

if [[ ${nb_anomalies} -gt 0 ]]; then
    echo "CRITICAL - Exposition du NAS non maîtrisée : $(printf '%s / ' "${anomalies[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $CRITICAL
fi

if [[ ${nb_avertissements} -gt 0 ]]; then
    echo "WARNING - Exposition du NAS à vérifier : $(printf '%s / ' "${avertissements[@]}" | sed 's, / $,,') | ${perfdata}"
    exit $WARNING
fi

echo "OK - Tous les ports autorisés sont filtrés, DROP final actif, ${nb_baux} bail(s) UPnP conforme(s) | ${perfdata}"
exit $OK
