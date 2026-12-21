#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_ldap.sh
# Description : Vérifie un annuaire LDAP (OpenLDAP, 389ds, FreeIPA, Active
#               Directory) : connexion et authentification (bind simple),
#               temps de réponse, recherche réelle dans la base, nombre
#               minimal d'entrées, et retard de réplication OpenLDAP par
#               comparaison du contextCSN avec d'autres serveurs
# Date        : 2026-12-21
# Version     : 1.0
# Usage       : ./check_ldap.sh <ip> [-p <port>] [-S] [-Z] [-k] [-b <base>]
#               [-f <filtre>] [-n <min_entrees>] [-C <credentials>]
#               [-R <ip_replique,...>] [-w <ms>] [-c <ms>] [-W <s>] [-X <s>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Un port 389 ouvert ne prouve rien : un slapd dont la base est corrompue ou
# un contrôleur de domaine dont l'annuaire est en pause accepte la connexion
# TCP et répond au RootDSE. La sonde fait donc un bind authentifié PUIS une
# recherche dans la base, ce qu'une application fait à chaque connexion
# d'utilisateur.
#
# Sans fichier d'identifiants, le bind est anonyme et seul le RootDSE est lu
# (la plupart des annuaires refusent toute autre lecture anonyme). La base de
# recherche est lue dans le RootDSE (defaultNamingContext sur AD, premier
# namingContexts ailleurs) si -b n'est pas fourni.
#
# Réplication (-R) : en réplication syncrepl, chaque serveur expose dans
# contextCSN l'horodatage de la dernière modification appliquée. Le retard
# d'une réplique est l'écart entre son contextCSN et celui du serveur
# interrogé (fournisseur), par identifiant de serveur (SID) en multi-maître.
# Un annuaire sans écriture récente garde un contextCSN ancien partout :
# c'est l'ÉCART qui compte, pas l'âge. Active Directory n'expose pas de
# contextCSN : sa réplication se contrôle sur le DC (check_ad_replication.ps1).
#
# Fichier d'identifiants (-C, défaut /etc/centreon/ldap_credentials.conf) :
#   LDAP_BIND_DN="cn=supervision,ou=services,dc=exemple,dc=lan"
#   LDAP_BIND_PASS="..."
# Le mot de passe est transmis à ldapsearch par un fichier temporaire (-y),
# jamais sur la ligne de commande visible dans ps.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Contrôle anonyme (RootDSE) :
#   ./check_ldap.sh 10.243.210.94
#
#   Bind authentifié en LDAPS, au moins 50 comptes sous ou=people :
#   ./check_ldap.sh 10.243.210.94 -S -C /etc/centreon/ldap_credentials.conf -b ou=people,dc=exemple,dc=lan -f '(objectClass=inetOrgPerson)' -n 50
#
#   Fournisseur OpenLDAP et ses deux répliques :
#   ./check_ldap.sh 10.243.210.94 -C /etc/centreon/ldap_credentials.conf -R 10.243.210.95,10.243.210.96
#
#   --- Commande Centreon (exécution depuis le poller) ---
#   $USER1$/check_ldap.sh $HOSTADDRESS$
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

ip=""
port=""
ldaps=0
starttls=0
insecure=0
base=""
filtre="(objectClass=*)"
min_entrees=""
fichier_creds="/etc/centreon/ldap_credentials.conf"
creds_explicite=0
repliques=""
seuil_warning=1000
seuil_critical=3000
repli_warning=300
repli_critical=900
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") <ip> [options]

  <ip>  Adresse du serveur LDAP (premier argument)
  -p  Port (défaut 389, 636 avec -S)
  -S  LDAPS (TLS dès la connexion)
  -Z  StartTLS sur le port 389
  -k  Ne pas vérifier le certificat du serveur
  -b  Base de recherche (défaut : lue dans le RootDSE)
  -f  Filtre de recherche (défaut (objectClass=*))
  -n  Nombre minimal d'entrées renvoyées par la recherche (sous-arbre)
  -C  Fichier d'identifiants LDAP_BIND_DN / LDAP_BIND_PASS
      (défaut /etc/centreon/ldap_credentials.conf ; absent = bind anonyme)
  -R  Répliques OpenLDAP à comparer, séparées par des virgules (hôte ou hôte:port)
  -w  Temps de réponse bind + recherche avant WARNING en ms (défaut 1000)
  -c  Temps de réponse bind + recherche avant CRITICAL en ms (défaut 3000)
  -W  Retard de réplication avant WARNING en secondes (défaut 300)
  -X  Retard de réplication avant CRITICAL en secondes (défaut 900)
  -t  Délai réseau maximum en secondes (défaut 10)
AIDE
}

[[ "${1:-}" == "-h" ]] && { afficher_aide; exit $UNKNOWN; }
if [[ -n "${1:-}" && "$1" != -* ]]; then
    ip=$1
    shift
fi

while getopts "p:SZkb:f:n:C:R:w:c:W:X:t:h" opt; do
    case $opt in
        p) port="$OPTARG" ;;
        S) ldaps=1 ;;
        Z) starttls=1 ;;
        k) insecure=1 ;;
        b) base="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        n) min_entrees="$OPTARG" ;;
        C) fichier_creds="$OPTARG"; creds_explicite=1 ;;
        R) repliques="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        W) repli_warning="$OPTARG" ;;
        X) repli_critical="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done
shift $((OPTIND - 1))

[[ -z "$ip" ]] && { echo "UNKNOWN - Adresse du serveur LDAP manquante (premier argument)"; exit $UNKNOWN; }
[[ $# -gt 0 ]] && { echo "UNKNOWN - Argument inattendu : $1 (l'adresse doit être le premier argument)"; exit $UNKNOWN; }
command -v ldapsearch >/dev/null 2>&1 || { echo "UNKNOWN - ldapsearch introuvable (openldap-clients / ldap-utils)"; exit $UNKNOWN; }
(( ldaps == 1 && starttls == 1 )) && { echo "UNKNOWN - -S et -Z sont exclusifs"; exit $UNKNOWN; }

schema="ldap"
(( ldaps == 1 )) && schema="ldaps"
[[ -z "$port" ]] && { port=389; (( ldaps == 1 )) && port=636; }
(( insecure == 1 )) && export LDAPTLS_REQCERT=never

bind_dn=""
fichier_mdp=""
if [[ -f "$fichier_creds" ]]; then
    [[ -r "$fichier_creds" ]] || { echo "UNKNOWN - ${fichier_creds} illisible par $(id -un)"; exit $UNKNOWN; }
    # shellcheck source=/dev/null
    source "$fichier_creds"
    bind_dn="${LDAP_BIND_DN:-}"
    if [[ -n "$bind_dn" ]]; then
        fichier_mdp=$(mktemp) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
        trap 'rm -f "$fichier_mdp"' EXIT
        chmod 600 "$fichier_mdp"
        printf '%s' "${LDAP_BIND_PASS:-}" > "$fichier_mdp"
    fi
elif (( creds_explicite == 1 )); then
    echo "UNKNOWN - Fichier d'identifiants introuvable : ${fichier_creds}"
    exit $UNKNOWN
fi

# Lance ldapsearch avec les options communes (TLS, bind, délais) contre un serveur
interroger() {
    local serveur=$1
    shift
    # Une réplique peut porter son propre port : 10.243.210.95:1389
    [[ "$serveur" != *:* ]] && serveur="${serveur}:${port}"
    local options=(-LLL -o ldif-wrap=no -o "nettimeout=${delai}" -l "$delai" -H "${schema}://${serveur}")
    (( starttls == 1 )) && options+=(-ZZ)
    if [[ -n "$bind_dn" ]]; then
        options+=(-x -D "$bind_dn" -y "$fichier_mdp")
    else
        options+=(-x)
    fi
    timeout -k 2 $((delai + 5)) ldapsearch "${options[@]}" "$@" 2>&1
}

# Traduit le code retour de ldapsearch en message lisible
traduire_erreur() {
    case $1 in
        -1|255) echo "serveur injoignable" ;;
        49) echo "identifiants refusés (invalid credentials)" ;;
        50) echo "droits insuffisants" ;;
        32) echo "base de recherche inexistante" ;;
        51|52|53) echo "annuaire occupé ou indisponible" ;;
        124|137) echo "délai de ${delai}s dépassé" ;;
        *) echo "erreur LDAP ${1}" ;;
    esac
}

debut=$(date +%s%N)
rootdse=$(interroger "$ip" -s base -b "" '(objectClass=*)' defaultNamingContext namingContexts)
code=$?
if [[ $code -ne 0 ]]; then
    message=$(traduire_erreur "$code")
    detail=$(grep -m1 -E '^ldap_|additional info' <<< "$rootdse" | cut -c1-120)
    echo "CRITICAL - LDAP ${ip}:${port} : ${message}${detail:+ (${detail})}"
    exit $CRITICAL
fi

if [[ -z "$base" ]]; then
    base=$(awk -F': ' '/^defaultNamingContext:/ { print $2; exit }' <<< "$rootdse")
    [[ -z "$base" ]] && base=$(awk -F': ' '/^namingContexts:/ && $2 != "" && $2 !~ /^(cn=config|o=netscaperoot)$/ { print $2; exit }' <<< "$rootdse")
fi

nb_entrees=""
if [[ -n "$bind_dn" && -n "$base" ]]; then
    if [[ -n "$min_entrees" ]]; then
        resultat=$(interroger "$ip" -b "$base" -s sub "$filtre" 1.1)
    else
        resultat=$(interroger "$ip" -b "$base" -s base "$filtre" 1.1)
    fi
    code=$?
    if [[ $code -ne 0 ]]; then
        echo "CRITICAL - LDAP ${ip}:${port} : recherche dans ${base} en échec, $(traduire_erreur "$code") | 'temps'=$(( ($(date +%s%N) - debut) / 1000000 ))ms;${seuil_warning};${seuil_critical};0"
        exit $CRITICAL
    fi
    nb_entrees=$(grep -c '^dn:' <<< "$resultat")
fi
temps=$(( ($(date +%s%N) - debut) / 1000000 ))

perfdata="'temps'=${temps}ms;${seuil_warning};${seuil_critical};0"
[[ -n "$nb_entrees" ]] && perfdata+=" 'entrees'=${nb_entrees};${min_entrees};;0"

etat=$OK
problemes=()
if (( temps >= seuil_critical )); then
    etat=$CRITICAL; problemes+=("temps de réponse ${temps} ms")
elif (( temps >= seuil_warning )); then
    etat=$WARNING; problemes+=("temps de réponse ${temps} ms")
fi

if [[ -n "$min_entrees" && -n "$nb_entrees" ]] && (( nb_entrees < min_entrees )); then
    etat=$CRITICAL; problemes+=("${nb_entrees} entrée(s) pour ${filtre}, ${min_entrees} attendue(s) au minimum")
fi

# ── Réplication OpenLDAP par contextCSN ────────────────────────────────────
# Convertit un CSN (20261221193012.123456Z#000000#001#000000) en
# « SID epoch » ; la date du CSN est en UTC
csn_vers_epoch() {
    local csn ligne horodatage sid
    while read -r csn; do
        horodatage=${csn%%.*}
        sid=$(cut -d'#' -f3 <<< "$csn")
        ligne=$(TZ=UTC date -d "${horodatage:0:8} ${horodatage:8:2}:${horodatage:10:2}:${horodatage:12:2}" +%s 2>/dev/null)
        [[ -n "$ligne" ]] && echo "${sid} ${ligne}"
    done
}

texte_repli=""
if [[ -n "$repliques" ]]; then
    [[ -z "$base" ]] && { echo "UNKNOWN - LDAP ${ip} : base inconnue, préciser -b pour comparer la réplication"; exit $UNKNOWN; }
    reference=$(interroger "$ip" -s base -b "$base" '(objectClass=*)' contextCSN | awk '/^contextCSN:/ { print $2 }' | csn_vers_epoch)
    [[ -z "$reference" ]] && { echo "UNKNOWN - LDAP ${ip} : aucun contextCSN sur ${base} (réplication syncrepl absente ou attribut non lisible)"; exit $UNKNOWN; }
    retard_max=0
    IFS=',' read -ra liste_repliques <<< "$repliques"
    for replique in "${liste_repliques[@]}"; do
        csn_replique=$(interroger "$replique" -s base -b "$base" '(objectClass=*)' contextCSN)
        code=$?
        if [[ $code -ne 0 ]]; then
            etat=$CRITICAL; problemes+=("réplique ${replique} : $(traduire_erreur "$code")")
            continue
        fi
        csn_replique=$(awk '/^contextCSN:/ { print $2 }' <<< "$csn_replique" | csn_vers_epoch)
        retard=0
        while read -r sid epoch_ref; do
            epoch_rep=$(awk -v s="$sid" '$1 == s { print $2 }' <<< "$csn_replique")
            if [[ -z "$epoch_rep" ]]; then
                retard=-1; break
            fi
            (( epoch_ref - epoch_rep > retard )) && retard=$(( epoch_ref - epoch_rep ))
        done <<< "$reference"
        if (( retard < 0 )); then
            etat=$CRITICAL; problemes+=("réplique ${replique} : SID ${sid} jamais répliqué")
            continue
        fi
        (( retard > retard_max )) && retard_max=$retard
        if (( retard >= repli_critical )); then
            etat=$CRITICAL; problemes+=("réplique ${replique} en retard de ${retard} s")
        elif (( retard >= repli_warning )); then
            (( etat < WARNING )) && etat=$WARNING
            problemes+=("réplique ${replique} en retard de ${retard} s")
        fi
    done
    perfdata+=" 'retard_replication'=${retard_max}s;${repli_warning};${repli_critical};0"
    texte_repli=", ${#liste_repliques[@]} réplique(s) à jour (retard max ${retard_max} s)"
fi

authentification="bind anonyme, RootDSE lu"
[[ -n "$bind_dn" ]] && authentification="bind authentifié, recherche dans ${base} réussie"
[[ -n "$nb_entrees" && -n "$min_entrees" ]] && authentification+=" (${nb_entrees} entrée(s))"

if (( etat != OK )); then
    etiquette="WARNING"
    (( etat == CRITICAL )) && etiquette="CRITICAL"
    detail=$(printf '%s / ' "${problemes[@]}")
    echo "${etiquette} - LDAP ${ip}:${port} : ${detail% / } | ${perfdata}"
    exit $etat
fi

echo "OK - LDAP ${ip}:${port} : ${authentification}${texte_repli}, ${temps} ms | ${perfdata}"
exit $OK
