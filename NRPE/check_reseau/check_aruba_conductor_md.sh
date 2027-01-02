#!/bin/bash
#
# Nom         : check_aruba_conductor_md.sh
# Description : État des contrôleurs gérés vus par un Aruba Mobility Conductor
# Version     : 1.2
# Modif       : 1.2 : motifs de case entre guillemets
#
# Supervision des contrôleurs gérés (managed devices) vus par un Aruba
# Mobility Master / Mobility Conductor, via la table wlsxSysExtSwitchListTable
# (WLSX-SYSTEMEXT-MIB, OID .1.3.6.1.4.1.14823.2.2.1.2.1.19.1).
#
# Pourquoi une sonde maison : le mode controller-status du plugin Centreon
# indexe les contrôleurs par leur nom (sysExtSwitchName). Sur ce conductor,
# le nom est vide pour toutes les entrées : elles s'écrasent entre elles,
# une seule est affichée et le compteur global disparaît. Ici on indexe
# par l'adresse IP, qui est l'index réel de la table.
#
# Colonnes utilisées :
#   .2 = rôle   (1 = master, 2 = local / managed device, 3 = backup master)
#   .5 = statut (1 = active, 2 = inactive)
#
# Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
#

# Codes retour Nagios
ETAT_OK=0
ETAT_WARNING=1
ETAT_CRITICAL=2
ETAT_UNKNOWN=3

OID_BASE=".1.3.6.1.4.1.14823.2.2.1.2.1.19.1"
OID_ROLE="${OID_BASE}.2"
OID_STATUT="${OID_BASE}.5"

# Valeurs par défaut
HOTE=""
UTILISATEUR=""
PROTO_AUTH="SHA"
PASS_AUTH=""
PROTO_PRIV="AES"
PASS_PRIV=""
SEUIL_WARNING=""
SEUIL_CRITICAL=""
DELAI=15

usage() {
    cat <<EOF
Usage : $(basename "$0") -H <hôte> -u <utilisateur> -A <passphrase auth> -X <passphrase priv> [options]

  -H  Adresse du Mobility Conductor
  -u  Utilisateur SNMPv3
  -a  Protocole d'authentification (défaut : SHA)
  -A  Passphrase d'authentification
  -x  Protocole de chiffrement (défaut : AES)
  -X  Passphrase de chiffrement
  -w  WARNING si le nombre de contrôleurs gérés actifs est inférieur à cette valeur
  -c  CRITICAL si le nombre de contrôleurs gérés actifs est inférieur à cette valeur
  -t  Délai maximal d'exécution en secondes (défaut : 15)
  -h  Affiche cette aide

Tout contrôleur géré au statut 'inactive' déclenche un CRITICAL.

Exemple :
  $(basename "$0") -H 198.51.100.216 -u imc -A 'xxx' -X 'yyy' -w 3 -c 2
EOF
}

while getopts "H:u:a:A:x:X:w:c:t:h" opt; do
    case "$opt" in
        H) HOTE="$OPTARG" ;;
        u) UTILISATEUR="$OPTARG" ;;
        a) PROTO_AUTH="$OPTARG" ;;
        A) PASS_AUTH="$OPTARG" ;;
        x) PROTO_PRIV="$OPTARG" ;;
        X) PASS_PRIV="$OPTARG" ;;
        w) SEUIL_WARNING="$OPTARG" ;;
        c) SEUIL_CRITICAL="$OPTARG" ;;
        t) DELAI="$OPTARG" ;;
        h) usage; exit $ETAT_UNKNOWN ;;
        *) usage; exit $ETAT_UNKNOWN ;;
    esac
done

# Contrôle des paramètres obligatoires
if [[ -z "$HOTE" || -z "$UTILISATEUR" || -z "$PASS_AUTH" || -z "$PASS_PRIV" ]]; then
    echo "UNKNOWN: paramètres manquants (-H, -u, -A et -X sont obligatoires)"
    exit $ETAT_UNKNOWN
fi

for valeur in "$SEUIL_WARNING" "$SEUIL_CRITICAL" "$DELAI"; do
    if [[ -n "$valeur" && ! "$valeur" =~ ^[0-9]+$ ]]; then
        echo "UNKNOWN: valeur numérique attendue, reçu '$valeur'"
        exit $ETAT_UNKNOWN
    fi
done

if ! command -v snmpwalk >/dev/null 2>&1; then
    echo "UNKNOWN: commande snmpwalk introuvable (paquet net-snmp-utils / snmp)"
    exit $ETAT_UNKNOWN
fi

# Identifiants dans un snmp.conf privé : absents de la liste des processus
dossier_snmp=$(mktemp -d) || { echo "UNKNOWN: mktemp impossible"; exit $ETAT_UNKNOWN; }
trap 'rm -rf "$dossier_snmp"' EXIT
export SNMPCONFPATH="$dossier_snmp"
printf 'defAuthPassphrase "%s"\ndefPrivPassphrase "%s"\n' "$PASS_AUTH" "$PASS_PRIV" > "${dossier_snmp}/snmp.conf"

# Interrogation SNMPv3 d'une colonne de la table (sortie numérique : "OID valeur")
interroger() {
    timeout "$DELAI" snmpwalk -v3 -l authPriv \
        -u "$UTILISATEUR" -a "$PROTO_AUTH" \
        -x "$PROTO_PRIV" \
        -On -Oq -Oe -t 5 -r 1 "$HOTE" "$1" 2>&1
}

# Vérifie le résultat d'une interrogation et sort en UNKNOWN si besoin
controler_resultat() {
    local code="$1" sortie="$2" libelle="$3"
    if [[ "$code" -eq 124 ]]; then
        echo "UNKNOWN: délai de ${DELAI}s dépassé lors de la lecture de la colonne ${libelle}"
        exit $ETAT_UNKNOWN
    fi
    if [[ "$code" -ne 0 ]]; then
        echo "UNKNOWN: échec SNMP sur la colonne ${libelle} : $(head -n1 <<< "$sortie")"
        exit $ETAT_UNKNOWN
    fi
    if [[ -z "$sortie" || "$sortie" == *"No Such"* ]]; then
        echo "UNKNOWN: table wlsxSysExtSwitchListTable vide ou absente sur $HOTE (est-ce bien le conductor ?)"
        exit $ETAT_UNKNOWN
    fi
}

SORTIE_ROLE=$(interroger "$OID_ROLE")
controler_resultat $? "$SORTIE_ROLE" "rôle"

SORTIE_STATUT=$(interroger "$OID_STATUT")
controler_resultat $? "$SORTIE_STATUT" "statut"

# Indexation par adresse IP (suffixe de l'OID)
declare -A ROLE STATUT
while read -r oid valeur; do
    [[ "$oid" == "${OID_ROLE}."* ]] || continue
    ROLE["${oid#"${OID_ROLE}."}"]="$valeur"
done <<< "$SORTIE_ROLE"

while read -r oid valeur; do
    [[ "$oid" == "${OID_STATUT}."* ]] || continue
    STATUT["${oid#"${OID_STATUT}."}"]="$valeur"
done <<< "$SORTIE_STATUT"

# Décompte des contrôleurs gérés (rôle 2 = local)
TOTAL=0
ACTIFS=0
LISTE_ACTIFS=""
LISTE_INACTIFS=""
DETAIL=""

for ip in $(printf '%s\n' "${!ROLE[@]}" | sort -V); do
    case "${ROLE[$ip]}" in
        1) libelle_role="master" ;;
        2) libelle_role="local" ;;
        3) libelle_role="backup master" ;;
        *) libelle_role="inconnu (${ROLE[$ip]})" ;;
    esac
    case "${STATUT[$ip]:-}" in
        1) libelle_statut="actif" ;;
        2) libelle_statut="inactif" ;;
        *) libelle_statut="statut inconnu" ;;
    esac
    DETAIL+="${ip} : rôle ${libelle_role}, ${libelle_statut}"$'\n'

    # Seuls les managed devices entrent dans le décompte
    [[ "${ROLE[$ip]}" == "2" ]] || continue
    TOTAL=$((TOTAL + 1))
    if [[ "${STATUT[$ip]:-}" == "1" ]]; then
        ACTIFS=$((ACTIFS + 1))
        LISTE_ACTIFS+="${LISTE_ACTIFS:+, }${ip}"
    else
        LISTE_INACTIFS+="${LISTE_INACTIFS:+, }${ip}"
    fi
done

INACTIFS=$((TOTAL - ACTIFS))

# Détermination de l'état
ETAT=$ETAT_OK
MOTIFS=""

if [[ "$INACTIFS" -gt 0 ]]; then
    ETAT=$ETAT_CRITICAL
    MOTIFS+=" - contrôleur(s) inactif(s) : ${LISTE_INACTIFS}"
fi

if [[ -n "$SEUIL_CRITICAL" && "$ACTIFS" -lt "$SEUIL_CRITICAL" ]]; then
    ETAT=$ETAT_CRITICAL
    MOTIFS+=" - moins de ${SEUIL_CRITICAL} contrôleurs actifs"
elif [[ -n "$SEUIL_WARNING" && "$ACTIFS" -lt "$SEUIL_WARNING" && "$ETAT" -eq $ETAT_OK ]]; then
    ETAT=$ETAT_WARNING
    MOTIFS+=" - moins de ${SEUIL_WARNING} contrôleurs actifs"
fi

case "$ETAT" in
    "$ETAT_OK")       PREFIXE="OK" ;;
    "$ETAT_WARNING")  PREFIXE="WARNING" ;;
    "$ETAT_CRITICAL") PREFIXE="CRITICAL" ;;
esac

# Seuils au format plage Nagios (alerte si inférieur à N => "N:")
PERF_W="${SEUIL_WARNING:+${SEUIL_WARNING}:}"
PERF_C="${SEUIL_CRITICAL:+${SEUIL_CRITICAL}:}"

echo "${PREFIXE}: ${ACTIFS}/${TOTAL} contrôleurs gérés actifs sur ${HOTE}${MOTIFS} (actifs : ${LISTE_ACTIFS:-aucun})" \
     "| 'md_actifs'=${ACTIFS};${PERF_W};${PERF_C};0;${TOTAL} 'md_inactifs'=${INACTIFS};;;0;${TOTAL} 'md_total'=${TOTAL};;;0;"
printf '%s' "$DETAIL"

exit $ETAT
