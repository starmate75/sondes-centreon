#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_certificats.sh
# Description : Contrôle les certificats TLS de libvirt (connexions
#               distantes qemu+tls) et de QEMU (migration, NBD, VNC, SPICE,
#               consoles série) : expiration, autorité qui ne les signe pas,
#               clé privée qui ne correspond pas, nom d'hôte absent
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_certificats.sh [-w <jours>] [-c <jours>]
#               [-r <racine>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, en root (sudo) : les clés
# privées ne sont lisibles que par root.
#
# Un certificat de libvirt expiré ne coupe rien de ce qui tourne : il fait
# échouer la prochaine migration à chaud, la prochaine connexion de l'outil
# de gestion ou de sauvegarde, souvent en pleine maintenance, quand on
# veut vider l'hôte. Les certificats de QEMU (migrate_tls, VNC, SPICE) sont
# lus à chaque démarrage de domaine : expirés, les domaines ne démarrent plus.
#
# Fichiers examinés : ceux que désignent libvirtd.conf / virtproxyd.conf
# (key_file, cert_file, ca_file) et qemu.conf (*_tls_x509_cert_dir), sinon
# les emplacements par défaut (/etc/pki/libvirt, /etc/pki/CA/cacert.pem,
# /etc/pki/qemu). Aucun certificat présent : OK, TLS non utilisé.
#
# Contrôles, par certificat :
#   - expiré, ou expiration dans moins de -c jours (défaut 7) → CRITICAL,
#     moins de -w jours (défaut 30)                         → WARNING
#   - certificat serveur ou client non signé par l'autorité (ca-cert.pem
#     du même répertoire, ou ca_file)                       → CRITICAL
#   - clé privée qui ne correspond pas au certificat         → CRITICAL
#   - certificat serveur dont ni le CN ni les SAN ne portent le nom de
#     l'hôte (les migrations par nom échouent la vérification) → WARNING
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Alerte à 60 jours :
#   sudo ./check_libvirt_certificats.sh -w 60 -c 15
#
#   --- Intégration NRPE ---
#   command[check_libvirt_certificats]=sudo /usr/lib/nagios/plugins/check_libvirt_certificats.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_certificats
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

jours_warning=30
jours_critical=7
racine=""

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -w  Jours avant expiration pour WARNING (défaut 30)
  -c  Jours avant expiration pour CRITICAL (défaut 7)
  -r  Racine alternative des fichiers de configuration et certificats (défaut /)
AIDE
}

while getopts "w:c:r:h" opt; do
    case $opt in
        w) jours_warning="$OPTARG" ;;
        c) jours_critical="$OPTARG" ;;
        r) racine="${OPTARG%/}" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v openssl >/dev/null 2>&1 || { echo "UNKNOWN - openssl introuvable"; exit $UNKNOWN; }

etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    if (( $1 == UNKNOWN )); then
        (( etat == OK )) && etat=$UNKNOWN
    elif (( etat == UNKNOWN || $1 > etat )); then
        etat=$1
    fi
    problemes+=("$2")
}

prefixe="Certificats libvirt $(uname -n)"
maintenant=$(date +%s)
noms_hote=" $(hostname -s 2>/dev/null) $(hostname -f 2>/dev/null) $(hostname 2>/dev/null) "

# Valeur d'une option « nom = "valeur" » non commentée d'un fichier de conf
option() { [[ -r "$1" ]] && sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$1" | tail -1; }

# Triplets « rôle|certificat|clé|autorité » à examiner
triplets=()
for conf in libvirtd.conf virtproxyd.conf; do
    f="${racine}/etc/libvirt/${conf}"
    [[ -r "$f" ]] || continue
    cert=$(option "$f" cert_file); cle=$(option "$f" key_file); ca=$(option "$f" ca_file)
    [[ -n "$cert" ]] && triplets+=("libvirt serveur|${racine}${cert}|${cle:+${racine}${cle}}|${racine}${ca:-/etc/pki/CA/cacert.pem}")
done
(( ${#triplets[@]} == 0 )) && triplets+=("libvirt serveur|${racine}/etc/pki/libvirt/servercert.pem|${racine}/etc/pki/libvirt/private/serverkey.pem|${racine}/etc/pki/CA/cacert.pem")
triplets+=("libvirt client|${racine}/etc/pki/libvirt/clientcert.pem|${racine}/etc/pki/libvirt/private/clientkey.pem|${racine}/etc/pki/CA/cacert.pem")
# Répertoires TLS de QEMU : défaut puis surcharges par usage
declare -A rep_vus=()
qemu_conf="${racine}/etc/libvirt/qemu.conf"
for cle_conf in default_tls_x509_cert_dir vnc_tls_x509_cert_dir spice_tls_x509_cert_dir migrate_tls_x509_cert_dir chardev_tls_x509_cert_dir backup_tls_x509_cert_dir nbd_tls_x509_cert_dir vxhs_tls_x509_cert_dir; do
    rep=$(option "$qemu_conf" "$cle_conf")
    [[ -z "$rep" && "$cle_conf" == "default_tls_x509_cert_dir" ]] && rep="/etc/pki/qemu"
    [[ -z "$rep" ]] && continue
    rep="${racine}${rep%/}"
    [[ -n "${rep_vus[$rep]:-}" ]] && continue
    rep_vus[$rep]=1
    usage=${cle_conf%%_tls*}; [[ "$usage" == "default" ]] && usage="QEMU"
    triplets+=("${usage} serveur|${rep}/server-cert.pem|${rep}/server-key.pem|${rep}/ca-cert.pem")
    triplets+=("${usage} client|${rep}/client-cert.pem|${rep}/client-key.pem|${rep}/ca-cert.pem")
done

declare -A ca_vues=()
nb=0; plus_proche=999999; plus_proche_nom=""
for t in "${triplets[@]}"; do
    IFS='|' read -r role cert cle ca <<< "$t"
    [[ -f "$cert" ]] || continue
    if [[ ! -r "$cert" ]]; then
        signaler $UNKNOWN "${cert} illisible par $(id -un) (lancer en root)"
        continue
    fi
    nb=$(( nb + 1 ))
    nom=$(basename "$cert")
    fin=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2)
    if [[ -z "$fin" ]]; then
        signaler $CRITICAL "${role} : ${cert} n'est pas un certificat lisible"
        continue
    fi
    jours=$(( ($(date -d "$fin" +%s) - maintenant) / 86400 ))
    (( jours < plus_proche )) && { plus_proche=$jours; plus_proche_nom="${role} (${nom})"; }
    if (( jours < 0 )); then
        signaler $CRITICAL "${role} : ${cert} expiré depuis $(( -jours )) jour(s)"
    elif (( jours < jours_critical )); then
        signaler $CRITICAL "${role} : ${cert} expire dans ${jours} jour(s)"
    elif (( jours < jours_warning )); then
        signaler $WARNING "${role} : ${cert} expire dans ${jours} jour(s)"
    fi
    if [[ -f "$ca" ]]; then
        if [[ -z "${ca_vues[$ca]:-}" ]]; then
            ca_vues[$ca]=1
            fin_ca=$(openssl x509 -in "$ca" -noout -enddate 2>/dev/null | cut -d= -f2)
            if [[ -n "$fin_ca" ]]; then
                jca=$(( ($(date -d "$fin_ca" +%s) - maintenant) / 86400 ))
                (( jca < jours_warning )) && signaler "$( (( jca < jours_critical )) && echo $CRITICAL || echo $WARNING )" "autorité ${ca} : expire dans ${jca} jour(s)"
            fi
        fi
        openssl verify -CAfile "$ca" "$cert" >/dev/null 2>&1 || signaler $CRITICAL "${role} : ${nom} non signé par l'autorité ${ca} ($(openssl verify -CAfile "$ca" "$cert" 2>&1 | grep -m1 -oE 'error [0-9]+.*' | cut -c1-80))"
    fi
    if [[ -n "$cle" && -f "$cle" ]]; then
        if [[ -r "$cle" ]]; then
            pub_cert=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | sha256sum)
            pub_cle=$(openssl pkey -in "$cle" -pubout 2>/dev/null | sha256sum)
            [[ "$pub_cert" != "$pub_cle" ]] && signaler $CRITICAL "${role} : la clé $(basename "$cle") ne correspond pas à ${nom}"
        fi
    fi
    if [[ "$role" == *serveur ]]; then
        noms=$(openssl x509 -in "$cert" -noout -subject -ext subjectAltName 2>/dev/null | grep -oE '(CN ?= ?|DNS:)[^,/ ]+' | sed -E 's/^(CN ?= ?|DNS:)//')
        trouve=0
        while IFS= read -r n; do
            [[ -n "$n" && "$noms_hote" == *" ${n} "* ]] && trouve=1
        done <<< "$noms"
        (( trouve == 0 )) && signaler $WARNING "${role} : ${nom} ne porte pas le nom de l'hôte ($(paste -sd, <<< "$noms" | cut -c1-80)), la vérification TLS par nom échouera"
    fi
done

perfdata="'certificats'=${nb};;;0"
if (( nb == 0 )); then
    texte_ok="aucun certificat TLS de libvirt ni de QEMU (TLS non utilisé)"
else
    perfdata+=" 'expiration_la_plus_proche'=${plus_proche}d;${jours_warning}:;${jours_critical}:"
    texte_ok="${nb} certificat(s) valide(s), signé(s) par leur autorité, prochaine expiration dans ${plus_proche} jour(s) : ${plus_proche_nom}"
fi

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    (( etat == UNKNOWN )) && etiquette="UNKNOWN"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - ${prefixe} : ${detail% / }${perfdata:+ | ${perfdata}}"
    exit $etat
fi
echo "OK - ${prefixe} : ${texte_ok}${perfdata:+ | ${perfdata}}"
exit $OK
