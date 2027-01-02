#!/bin/bash
#
# Nom         : check_aruba_cluster_ap.sh
# Description : Points d'accès d'un cluster de contrôleurs Aruba, dédupliqués entre contrôleurs
# Version     : 1.2
# Modif       : 1.2 : motifs de case entre guillemets
#
# Supervision consolidée des points d'accès (AP) d'un cluster de contrôleurs
# Aruba (managed devices), via la table wlsxWlanAPTable (WLSX-WLAN-MIB,
# OID .1.3.6.1.4.1.14823.2.2.1.5.2.1.4.1).
#
# Pourquoi une sonde consolidée : chaque contrôleur du cluster expose la
# table complète des AP, mais leurs vues divergent (entrées obsolètes,
# états différents d'un contrôleur à l'autre). Ici on interroge tous les
# contrôleurs, on déduplique par nom d'AP, et un AP n'est considéré down
# que s'il n'est up sur AUCUN contrôleur.
#
# Colonnes utilisées (index = adresse MAC de l'AP) :
#   .2  = adresse IP
#   .3  = nom
#   .4  = groupe
#   .19 = statut (1 = up, 2 = down)
#
# Développé avec amour par Romain Joire / https://www.linkedin.com/in/romain-joire/
#

# Codes retour Nagios
ETAT_OK=0
ETAT_WARNING=1
ETAT_CRITICAL=2
ETAT_UNKNOWN=3

OID_TABLE=".1.3.6.1.4.1.14823.2.2.1.5.2.1.4.1"
OID_IP="${OID_TABLE}.2"
OID_NOM="${OID_TABLE}.3"
OID_GROUPE="${OID_TABLE}.4"
OID_STATUT="${OID_TABLE}.19"

# Valeurs par défaut
CONTROLEURS=""
UTILISATEUR=""
PROTO_AUTH="SHA"
PASS_AUTH=""
PROTO_PRIV="AES"
PASS_PRIV=""
FILTRE_GROUPE=""
SEUIL_WARNING=1
SEUIL_CRITICAL=1
MINIMUM_AP=""
DELAI=50

usage() {
    cat <<EOF
Usage : $(basename "$0") -H <ip1,ip2,...> -u <utilisateur> -A <passphrase auth> -X <passphrase priv> [options]

  -H  Liste des contrôleurs du cluster, séparés par des virgules
  -u  Utilisateur SNMPv3
  -a  Protocole d'authentification (défaut : SHA)
  -A  Passphrase d'authentification
  -x  Protocole de chiffrement (défaut : AES)
  -X  Passphrase de chiffrement
  -g  Filtre sur le groupe d'AP (expression régulière, ex : '^TOUR$')
  -w  WARNING si le nombre d'AP down est supérieur ou égal à cette valeur (défaut : 1)
  -c  CRITICAL si le nombre d'AP down est supérieur ou égal à cette valeur (défaut : 1)
  -m  CRITICAL si le nombre total d'AP vus est inférieur à cette valeur
  -t  Délai maximal par contrôleur en secondes (défaut : 50)
  -h  Affiche cette aide

Un AP est considéré up s'il est up sur au moins un contrôleur.
Un contrôleur injoignable donne un WARNING, tant qu'au moins un répond.

Exemple :
  $(basename "$0") -H 192.0.2.190,192.0.2.191,192.0.2.192 -u imc -A 'xxx' -X 'yyy' -g '^TOUR$' -w 1 -c 3 -m 185
EOF
}

while getopts "H:u:a:A:x:X:g:w:c:m:t:h" opt; do
    case "$opt" in
        H) CONTROLEURS="$OPTARG" ;;
        u) UTILISATEUR="$OPTARG" ;;
        a) PROTO_AUTH="$OPTARG" ;;
        A) PASS_AUTH="$OPTARG" ;;
        x) PROTO_PRIV="$OPTARG" ;;
        X) PASS_PRIV="$OPTARG" ;;
        g) FILTRE_GROUPE="$OPTARG" ;;
        w) SEUIL_WARNING="$OPTARG" ;;
        c) SEUIL_CRITICAL="$OPTARG" ;;
        m) MINIMUM_AP="$OPTARG" ;;
        t) DELAI="$OPTARG" ;;
        h) usage; exit $ETAT_UNKNOWN ;;
        *) usage; exit $ETAT_UNKNOWN ;;
    esac
done

# Contrôle des paramètres obligatoires
if [[ -z "$CONTROLEURS" || -z "$UTILISATEUR" || -z "$PASS_AUTH" || -z "$PASS_PRIV" ]]; then
    echo "UNKNOWN: paramètres manquants (-H, -u, -A et -X sont obligatoires)"
    exit $ETAT_UNKNOWN
fi

for valeur in "$SEUIL_WARNING" "$SEUIL_CRITICAL" "$MINIMUM_AP" "$DELAI"; do
    if [[ -n "$valeur" && ! "$valeur" =~ ^[0-9]+$ ]]; then
        echo "UNKNOWN: valeur numérique attendue, reçu '$valeur'"
        exit $ETAT_UNKNOWN
    fi
done

if ! command -v snmpbulkwalk >/dev/null 2>&1; then
    echo "UNKNOWN: commande snmpbulkwalk introuvable (paquet net-snmp-utils / snmp)"
    exit $ETAT_UNKNOWN
fi

# Identifiants dans un snmp.conf privé : absents de la liste des processus
dossier_snmp=$(mktemp -d) || { echo "UNKNOWN: mktemp impossible"; exit $ETAT_UNKNOWN; }
trap 'rm -rf "$dossier_snmp"' EXIT
export SNMPCONFPATH="$dossier_snmp"
printf 'defAuthPassphrase "%s"\ndefPrivPassphrase "%s"\n' "$PASS_AUTH" "$PASS_PRIV" > "${dossier_snmp}/snmp.conf"

# Lecture d'une colonne en bulk, par petits paquets (-Cr10) pour éviter
# l'erreur tooBig observée en SNMPv3 sur ces contrôleurs
interroger() {
    local hote="$1" oid="$2"
    timeout "$DELAI" snmpbulkwalk -v3 -l authPriv \
        -u "$UTILISATEUR" -a "$PROTO_AUTH" \
        -x "$PROTO_PRIV" \
        -On -Oq -Oe -Cr10 -t 5 -r 1 "$hote" "$oid" 2>&1
}

# Retire les guillemets éventuels autour d'une valeur chaîne
nettoyer() {
    local v="$1"
    v="${v#\"}"
    v="${v%\"}"
    printf '%s' "$v"
}

# Données consolidées, indexées par nom d'AP
declare -A AP_GROUPE AP_IP AP_VU AP_UP AP_UP_SUR
DETAIL_CONTROLEURS=""
CONTROLEURS_OK=0
CONTROLEURS_KO=""

IFS=',' read -r -a LISTE_CONTROLEURS <<< "$CONTROLEURS"

for hote in "${LISTE_CONTROLEURS[@]}"; do
    hote="${hote// /}"
    [[ -n "$hote" ]] || continue

    # Lecture des 4 colonnes ; on s'arrête au premier échec pour ce contrôleur
    declare -A COL_NOM=() COL_GROUPE=() COL_IP=() COL_STATUT=()
    echec=""
    for colonne in NOM GROUPE IP STATUT; do
        case "$colonne" in
            NOM)    oid_col="$OID_NOM" ;;
            GROUPE) oid_col="$OID_GROUPE" ;;
            IP)     oid_col="$OID_IP" ;;
            STATUT) oid_col="$OID_STATUT" ;;
        esac
        sortie=$(interroger "$hote" "$oid_col")
        code=$?
        if [[ "$code" -eq 124 ]]; then
            echec="délai de ${DELAI}s dépassé"
            break
        elif [[ "$code" -ne 0 ]]; then
            echec="$(head -n1 <<< "$sortie")"
            break
        elif [[ -z "$sortie" || "$sortie" == *"No Such"* || "$sortie" == *"No more variables"* ]]; then
            echec="table des AP vide ou absente"
            break
        fi
        while read -r oid valeur; do
            [[ "$oid" == "${oid_col}."* ]] || continue
            index="${oid#"${oid_col}."}"
            valeur="$(nettoyer "$valeur")"
            case "$colonne" in
                NOM)    COL_NOM["$index"]="$valeur" ;;
                GROUPE) COL_GROUPE["$index"]="$valeur" ;;
                IP)     COL_IP["$index"]="$valeur" ;;
                STATUT) COL_STATUT["$index"]="$valeur" ;;
            esac
        done <<< "$sortie"
    done

    if [[ -n "$echec" ]]; then
        CONTROLEURS_KO+="${CONTROLEURS_KO:+, }${hote}"
        DETAIL_CONTROLEURS+="Contrôleur ${hote} : injoignable (${echec})"$'\n'
        unset COL_NOM COL_GROUPE COL_IP COL_STATUT
        continue
    fi

    CONTROLEURS_OK=$((CONTROLEURS_OK + 1))
    vus=0
    up=0
    for index in "${!COL_NOM[@]}"; do
        nom="${COL_NOM[$index]}"
        groupe="${COL_GROUPE[$index]:-}"
        [[ -n "$nom" ]] || nom="$index"

        # Filtre éventuel sur le groupe
        if [[ -n "$FILTRE_GROUPE" && ! "$groupe" =~ $FILTRE_GROUPE ]]; then
            continue
        fi

        vus=$((vus + 1))
        AP_VU["$nom"]=$(( ${AP_VU["$nom"]:-0} + 1 ))
        AP_GROUPE["$nom"]="$groupe"
        [[ -n "${COL_IP[$index]:-}" ]] && AP_IP["$nom"]="${COL_IP[$index]}"

        if [[ "${COL_STATUT[$index]:-}" == "1" ]]; then
            up=$((up + 1))
            AP_UP["$nom"]=1
            AP_UP_SUR["$nom"]+="${AP_UP_SUR["$nom"]:+, }${hote}"
        else
            AP_UP["$nom"]="${AP_UP["$nom"]:-0}"
        fi
    done
    DETAIL_CONTROLEURS+="Contrôleur ${hote} : ${vus} AP vus, ${up} up, $((vus - up)) down"$'\n'
    PERF_CONTROLEURS+=" 'ap_vus_${hote}'=${vus};;;0;"
    unset COL_NOM COL_GROUPE COL_IP COL_STATUT
done

# Aucun contrôleur n'a répondu
if [[ "$CONTROLEURS_OK" -eq 0 ]]; then
    echo "UNKNOWN: aucun contrôleur n'a répondu (${CONTROLEURS_KO})"
    printf '%s' "$DETAIL_CONTROLEURS"
    exit $ETAT_UNKNOWN
fi

# Consolidation : un AP est down s'il n'est up sur aucun contrôleur
TOTAL=0
NB_UP=0
NB_DOWN=0
LISTE_DOWN=""
DETAIL_DOWN=""

for nom in $(printf '%s\n' "${!AP_VU[@]}" | sort -V); do
    TOTAL=$((TOTAL + 1))
    if [[ "${AP_UP[$nom]}" == "1" ]]; then
        NB_UP=$((NB_UP + 1))
    else
        NB_DOWN=$((NB_DOWN + 1))
        LISTE_DOWN+="${LISTE_DOWN:+, }${nom}"
        DETAIL_DOWN+="AP ${nom} down sur ${AP_VU[$nom]} contrôleur(s) qui le voient [IP : ${AP_IP[$nom]:-inconnue}][Groupe : ${AP_GROUPE[$nom]:-inconnu}]"$'\n'
    fi
done

# Détermination de l'état
ETAT=$ETAT_OK
MOTIFS=""

if [[ "$NB_DOWN" -ge "$SEUIL_CRITICAL" && "$NB_DOWN" -gt 0 ]]; then
    ETAT=$ETAT_CRITICAL
    MOTIFS+=" - AP down : ${LISTE_DOWN}"
elif [[ "$NB_DOWN" -ge "$SEUIL_WARNING" && "$NB_DOWN" -gt 0 ]]; then
    ETAT=$ETAT_WARNING
    MOTIFS+=" - AP down : ${LISTE_DOWN}"
fi

if [[ -n "$MINIMUM_AP" && "$TOTAL" -lt "$MINIMUM_AP" ]]; then
    ETAT=$ETAT_CRITICAL
    MOTIFS+=" - moins de ${MINIMUM_AP} AP visibles"
fi

if [[ -n "$CONTROLEURS_KO" && "$ETAT" -eq $ETAT_OK ]]; then
    ETAT=$ETAT_WARNING
fi
[[ -n "$CONTROLEURS_KO" ]] && MOTIFS+=" - contrôleur(s) injoignable(s) : ${CONTROLEURS_KO}"

case "$ETAT" in
    "$ETAT_OK")       PREFIXE="OK" ;;
    "$ETAT_WARNING")  PREFIXE="WARNING" ;;
    "$ETAT_CRITICAL") PREFIXE="CRITICAL" ;;
esac

PERF_MIN="${MINIMUM_AP:+${MINIMUM_AP}:}"

echo "${PREFIXE}: ${NB_UP}/${TOTAL} AP up sur ${CONTROLEURS_OK} contrôleur(s)${MOTIFS}" \
     "| 'ap_total'=${TOTAL};;${PERF_MIN};0; 'ap_up'=${NB_UP};;;0;${TOTAL} 'ap_down'=${NB_DOWN};${SEUIL_WARNING};${SEUIL_CRITICAL};0;${TOTAL}${PERF_CONTROLEURS}"
printf '%s' "$DETAIL_DOWN"
printf '%s' "$DETAIL_CONTROLEURS"

exit $ETAT
