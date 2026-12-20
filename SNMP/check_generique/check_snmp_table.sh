#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_snmp_table.sh
# Description : Parcourt une table SNMP, filtre ses lignes par expression
#               régulière sur un OID de libellés, puis agrège les valeurs ou
#               applique les seuils ligne par ligne
# Date        : 2026-08-06
# Version     : 1.0
# Usage       : ./check_snmp_table.sh -H <hote> -o <oid_valeurs> [-L <oid_libelles>]
#               [-C <communaute>] [-v <version>] [-f <regex>] [-E <regex_exclusion>]
#               [-a <agregation>] [-p] [-w <warn>] [-c <crit>] [-x <diviseur>]
#               [-n <nom_metrique>] [-l <libelle>] [-U <unite>] [-i] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
oid_valeurs=""
oid_libelles=""
communaute="public"
version="2c"
filtre=""
exclusion=""
agregation="somme"
par_ligne=0
seuil_warning=""
seuil_critical=""
diviseur=""
nom_metrique="valeur"
libelle=""
unite=""
inverser=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> -o <oid_valeurs> [options]

  -H  Hôte à interroger (obligatoire)
  -o  OID racine des valeurs (obligatoire)
  -L  OID racine des libellés, pour nommer et filtrer les lignes
  -C  Communauté SNMP (défaut public)
  -v  Version SNMP : 1, 2c (défaut 2c)
  -f  Ne garder que les lignes dont le libellé correspond à cette regex
  -E  Exclure les lignes dont le libellé correspond à cette regex
  -a  Agrégation : somme (défaut), moyenne, max, min, nombre
  -p  Mode par ligne : applique les seuils à chaque ligne au lieu d'agréger
  -w  Seuil warning
  -c  Seuil critical
  -x  Diviseur appliqué aux valeurs
  -n  Nom de la métrique perfdata (défaut valeur)
  -l  Libellé affiché dans la sortie
  -U  Unité ajoutée au perfdata (ex: B, s, %)
  -i  Inverser les seuils (alerte si la valeur est INFÉRIEURE au seuil)
  -t  Délai maximum en secondes (défaut 10)
AIDE
}

while getopts "H:o:L:C:v:f:E:a:w:c:x:n:l:U:t:pih" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        o) oid_valeurs="$OPTARG" ;;
        L) oid_libelles="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        v) version="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        a) agregation="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        x) diviseur="$OPTARG" ;;
        n) nom_metrique="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        U) unite="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        p) par_ligne=1 ;;
        i) inverser=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"        ]] && { echo "UNKNOWN - Hôte manquant (-H)";        exit $UNKNOWN; }
[[ -z "$oid_valeurs" ]] && { echo "UNKNOWN - OID de valeurs manquant (-o)"; exit $UNKNOWN; }
command -v snmpwalk >/dev/null 2>&1 || { echo "UNKNOWN - snmpwalk introuvable (paquet snmp)"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="$nom_metrique"

case "$agregation" in
    somme|moyenne|max|min|nombre) ;;
    *) echo "UNKNOWN - Agrégation inconnue : ${agregation}"; exit $UNKNOWN ;;
esac

# Récupère une table SNMP sous la forme « index<TAB>valeur »
lire_table() {
    local racine="$1"
    snmpwalk -v "$version" -c "$communaute" -t "$delai" -r 1 -Oqn "$hote" "$racine" 2>/dev/null \
        | sed -E "s|^\.?${racine//./\\.}\.||; s/\"//g; s/ /\t/"
}

valeurs=$(lire_table "$oid_valeurs")
if [[ -z "$valeurs" ]]; then
    echo "CRITICAL - ${libelle} : aucune donnée pour ${oid_valeurs} sur ${hote}"
    exit $CRITICAL
fi
# snmpwalk répond sans erreur mais signale un OID absent dans le corps de la réponse
if grep -qE 'No Such (Object|Instance)|No more variables' <<< "$valeurs"; then
    echo "UNKNOWN - ${libelle} : OID ${oid_valeurs} inconnu de ${hote}"
    exit $UNKNOWN
fi

libelles=""
[[ -n "$oid_libelles" ]] && libelles=$(lire_table "$oid_libelles")

# Assemble index / libellé / valeur, en appliquant filtre et exclusion
lignes=$(awk -v filtre="$filtre" -v exclusion="$exclusion" -v div="$diviseur" '
    NR==FNR { nom[$1]=substr($0, index($0,"\t")+1); next }
    {
        index_ligne=$1
        valeur=substr($0, index($0,"\t")+1)
        etiquette=(index_ligne in nom) ? nom[index_ligne] : index_ligne
        if (filtre    != "" && etiquette !~ filtre)    next
        if (exclusion != "" && etiquette ~  exclusion) next
        if (valeur !~ /^-?[0-9]+([.][0-9]+)?$/) next
        if (div != "" && div != 0) valeur = valeur / div
        printf "%s\t%s\n", etiquette, valeur
    }
' <(echo "$libelles") <(echo "$valeurs"))

if [[ -z "$lignes" ]]; then
    echo "UNKNOWN - ${libelle} : aucune ligne ne correspond aux filtres"
    exit $UNKNOWN
fi

# Compare une valeur à un seuil dans le sens demandé
depasse() {
    local v="$1" s="$2"
    [[ -z "$s" ]] && return 1
    awk -v v="$v" -v s="$s" -v inv="$inverser" 'BEGIN { exit !(inv ? (v <= s) : (v >= s)) }'
}

if [[ $par_ligne -eq 1 ]]; then
    statut=$OK
    en_critique=""
    en_warning=""
    perfdata=""
    nombre=0

    while IFS=$'\t' read -r etiquette valeur; do
        [[ -z "$etiquette" ]] && continue
        nombre=$((nombre + 1))
        etiquette_propre=${etiquette//\'/}
        perfdata+="'${etiquette_propre}'=${valeur}${unite};${seuil_warning};${seuil_critical};0 "
        if depasse "$valeur" "$seuil_critical"; then
            en_critique+="${etiquette}=${valeur} "
            statut=$CRITICAL
        elif depasse "$valeur" "$seuil_warning"; then
            en_warning+="${etiquette}=${valeur} "
            [[ $statut -eq $OK ]] && statut=$WARNING
        fi
    done <<< "$lignes"

    if [[ $statut -eq $CRITICAL ]]; then
        echo "CRITICAL - ${libelle} : ${en_critique}| ${perfdata}"
    elif [[ $statut -eq $WARNING ]]; then
        echo "WARNING - ${libelle} : ${en_warning}| ${perfdata}"
    else
        echo "OK - ${libelle} : ${nombre} ligne(s) dans les seuils | ${perfdata}"
    fi
    exit $statut
fi

valeur=$(awk -F'\t' -v mode="$agregation" '
    { v=$2; n++; somme+=v; if (n==1 || v>max) max=v; if (n==1 || v<min) min=v }
    END {
        if (n==0) exit 1
        if      (mode=="somme")   printf "%.2f", somme
        else if (mode=="moyenne") printf "%.2f", somme/n
        else if (mode=="max")     printf "%.2f", max
        else if (mode=="min")     printf "%.2f", min
        else                      printf "%d", n
    }
' <<< "$lignes")

nombre_lignes=$(echo "$lignes" | grep -c .)
perfdata="'${nom_metrique}'=${valeur}${unite};${seuil_warning};${seuil_critical};0 'lignes'=${nombre_lignes};;;0"

if depasse "$valeur" "$seuil_critical"; then
    echo "CRITICAL - ${libelle} (${agregation} sur ${nombre_lignes} ligne(s)) : ${valeur}${unite} | ${perfdata}"
    exit $CRITICAL
elif depasse "$valeur" "$seuil_warning"; then
    echo "WARNING - ${libelle} (${agregation} sur ${nombre_lignes} ligne(s)) : ${valeur}${unite} | ${perfdata}"
    exit $WARNING
fi

echo "OK - ${libelle} (${agregation} sur ${nombre_lignes} ligne(s)) : ${valeur}${unite} | ${perfdata}"
exit $OK
