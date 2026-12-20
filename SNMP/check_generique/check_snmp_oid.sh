#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_snmp_oid.sh
# Description : Interroge un OID SNMP scalaire et lui applique des seuils.
#               Gère les jauges, les chaînes attendues et les compteurs, dont la
#               variation par seconde est calculée entre deux passages
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_snmp_oid.sh -H <hote> -o <oid> [-C <communaute>] [-v <version>]
#               [-w <warn>] [-c <crit>] [-e <valeur_attendue>] [-D] [-x <diviseur>]
#               [-n <nom_metrique>] [-l <libelle>] [-U <unite>] [-i] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"

hote=""
oid=""
communaute="public"
version="2c"
seuil_warning=""
seuil_critical=""
valeur_attendue=""
mode_compteur=0
diviseur=""
nom_metrique="valeur"
libelle=""
unite=""
inverser=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -o <oid> [options]

  -H  Hôte à interroger (obligatoire)
  -o  OID à lire (obligatoire)
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c (défaut 2c)
  -w  Seuil warning
  -c  Seuil critical
  -e  Valeur attendue (comparaison de chaîne, CRITICAL si différente)
  -D  Mode compteur : calcule la variation par seconde depuis le passage précédent
  -x  Diviseur appliqué à la valeur
  -n  Nom de la métrique perfdata (défaut valeur)
  -l  Libellé affiché dans la sortie
  -U  Unité ajoutée au perfdata (ex: B, s, %)
  -i  Inverser les seuils (alerte si la valeur est INFÉRIEURE au seuil)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

while getopts "H:o:C:v:w:c:e:x:n:l:U:t:Dih" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        o) oid="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        e) valeur_attendue="$OPTARG" ;;
        x) diviseur="$OPTARG" ;;
        n) nom_metrique="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        U) unite="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        D) mode_compteur=1 ;;
        i) inverser=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
[[ -z "$oid"  ]] && { echo "UNKNOWN - OID manquant (-o)";  exit $UNKNOWN; }
command -v snmpget >/dev/null 2>&1 || { echo "UNKNOWN - snmpget introuvable (paquet snmp)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="$nom_metrique"

brut=$(snmpget -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqv "$hote" "$oid" 2>&1)
if [[ $? -ne 0 || -z "$brut" ]]; then
    echo "CRITICAL - ${libelle} : interrogation SNMP échouée sur ${hote} (${brut:-aucune réponse})"
    exit $CRITICAL
fi

# snmpget -Oqv encadre les chaînes de guillemets
valeur=${brut//\"/}

if [[ -n "$valeur_attendue" ]]; then
    if [[ "$valeur" == "$valeur_attendue" ]]; then
        echo "OK - ${libelle} : ${valeur}"
        exit $OK
    fi
    echo "CRITICAL - ${libelle} : ${valeur} (attendu ${valeur_attendue})"
    exit $CRITICAL
fi

if ! [[ "$valeur" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
    echo "UNKNOWN - ${libelle} : valeur non numérique '${valeur}' et aucune valeur attendue (-e) fournie"
    exit $UNKNOWN
fi

# Mode compteur : on remonte la variation par seconde, pas la valeur brute
if [[ $mode_compteur -eq 1 ]]; then
    mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
    empreinte=$(echo "${hote}_${oid}" | tr -c 'a-zA-Z0-9' '_')
    fichier_cache="${REPERTOIRE_CACHE}/snmp_oid_${empreinte}.dat"
    maintenant=$(date +%s)

    if [[ -r "$fichier_cache" ]]; then
        read -r date_precedente valeur_precedente < "$fichier_cache"
    fi
    echo "${maintenant} ${valeur}" > "$fichier_cache" 2>/dev/null

    if [[ -z "${valeur_precedente:-}" ]]; then
        echo "UNKNOWN - ${libelle} : première mesure, variation disponible au prochain passage"
        exit $UNKNOWN
    fi

    ecart_temps=$((maintenant - date_precedente))
    [[ $ecart_temps -le 0 ]] && { echo "UNKNOWN - ${libelle} : intervalle nul entre deux mesures"; exit $UNKNOWN; }

    # Un compteur qui recule signale un redémarrage de l'équipement ou un débordement
    if awk -v a="$valeur" -v b="$valeur_precedente" 'BEGIN{ exit !(a < b) }'; then
        echo "UNKNOWN - ${libelle} : compteur réinitialisé, mesure ignorée"
        exit $UNKNOWN
    fi

    valeur=$(awk -v a="$valeur" -v b="$valeur_precedente" -v t="$ecart_temps" 'BEGIN{ printf "%.2f", (a-b)/t }')
fi

if [[ -n "$diviseur" ]]; then
    valeur=$(awk -v v="$valeur" -v d="$diviseur" 'BEGIN{ if (d==0) exit 1; printf "%.2f", v/d }') \
        || { echo "UNKNOWN - Diviseur invalide (-x)"; exit $UNKNOWN; }
fi

perfdata="'${nom_metrique}'=${valeur}${unite};${seuil_warning};${seuil_critical};0"

# Compare une valeur à un seuil dans le sens demandé
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" -v inv="$inverser" 'BEGIN { exit !(inv ? (v <= s) : (v >= s)) }'
}

if depasse "$valeur" "$seuil_critical"; then
    echo "CRITICAL - ${libelle} : ${valeur}${unite} | ${perfdata}"
    exit $CRITICAL
elif depasse "$valeur" "$seuil_warning"; then
    echo "WARNING - ${libelle} : ${valeur}${unite} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} : ${valeur}${unite} | ${perfdata}"
exit $OK
