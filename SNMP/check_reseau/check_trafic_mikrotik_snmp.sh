#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_trafic_mikrotik_snmp.sh
# Description : Mesure le débit entrant et sortant des interfaces d'un équipement
#               via l'IF-MIB (compteurs 64 bits ifHC*, repli 32 bits), en Mbit/s
#               ou en % de la vitesse du lien, et alerte sur une interface
#               activée mais sans lien. SNMP v2c ou v3. Équivalent NRPE :
#               check_trafic_interface.sh
# Date        : 2026-12-23
# Version     : 1.1
# Usage       : ./check_trafic_mikrotik_snmp.sh -H <hote> [-i <regex_interface>]
#               [-v 3 -u <utilisateur> -A <mdp_auth> -X <mdp_chiffrement>
#               [-L <niveau>] [-a <SHA|MD5|...>] [-x <AES|DES|...>]]
#               [-v 2c -C <communaute>] [-U <%|Mb>] [-w <warn>] [-c <crit>]
#               [-S <descendant[:montant]>] [-E] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly REPERTOIRE_CACHE="/var/cache/centreon"
# IF-MIB / IF-MIB::ifXTable
readonly OID_IFNAME="1.3.6.1.2.1.31.1.1.1.1"
readonly OID_IFDESCR="1.3.6.1.2.1.2.2.1.2"
readonly OID_IFALIAS="1.3.6.1.2.1.31.1.1.1.18"
readonly OID_ADMIN="1.3.6.1.2.1.2.2.1.7"
readonly OID_OPER="1.3.6.1.2.1.2.2.1.8"
readonly OID_VITESSE_HAUTE="1.3.6.1.2.1.31.1.1.1.15"
readonly OID_HC_IN="1.3.6.1.2.1.31.1.1.1.6"
readonly OID_HC_OUT="1.3.6.1.2.1.31.1.1.1.10"
readonly OID_IN_32="1.3.6.1.2.1.2.2.1.10"
readonly OID_OUT_32="1.3.6.1.2.1.2.2.1.16"

hote=""
version="3"
communaute="public"
utilisateur=""
niveau="authPriv"
proto_auth="SHA"
mdp_auth=""
proto_chiffrement="AES"
mdp_chiffrement=""
motif=""
unite="%"
seuil_warning=""
seuil_critical=""
vitesse_forcee=""
ignorer_sans_lien=0
delai=10

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <hote> [options]

  -H  Équipement à interroger (obligatoire)
  -i  Expression régulière (ERE) sur le nom d'interface (ifName, sinon ifDescr).
      Défaut : toutes les interfaces
  -v  Version SNMP : 3 (défaut) ou 2c
  -C  Communauté (v2c, défaut public)
  -u  Utilisateur SNMPv3
  -L  Niveau de sécurité v3 : authPriv (défaut), authNoPriv, noAuthNoPriv
  -a  Protocole d'authentification v3 (défaut SHA ; MD5, SHA-256…)
  -A  Mot de passe d'authentification v3
  -x  Protocole de chiffrement v3 (défaut AES ; DES, AES-256…)
  -X  Mot de passe de chiffrement v3
  -U  Unité des seuils : % de la vitesse du lien (défaut) ou Mb (Mbit/s)
  -w  Seuil warning (appliqué à chaque sens)
  -c  Seuil critical (appliqué à chaque sens)
  -S  Vitesse réelle en Mbit/s, descendant[:montant], à la place de ifHighSpeed.
      Pour un lien WAN, la vitesse du port ne dit rien du débit de l'abonnement
  -E  Ignorer les interfaces activées mais sans lien (sinon CRITICAL)
  -t  Délai maximum en secondes par requête (défaut 10)

Les débits sont calculés entre deux passages : le premier passage renvoie UNKNOWN.
AIDE
}

while getopts "H:i:v:C:u:L:a:A:x:X:U:w:c:S:t:Eh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        i) motif="$OPTARG" ;;
        v) version="$OPTARG" ;;
        C) communaute="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        L) niveau="$OPTARG" ;;
        a) proto_auth="$OPTARG" ;;
        A) mdp_auth="$OPTARG" ;;
        x) proto_chiffrement="$OPTARG" ;;
        X) mdp_chiffrement="$OPTARG" ;;
        U) unite="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        S) vitesse_forcee="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        E) ignorer_sans_lien=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote" ]] && { echo "UNKNOWN - Hôte manquant (-H)"; exit $UNKNOWN; }
command -v snmpget      >/dev/null 2>&1 || { echo "UNKNOWN - snmpget introuvable (paquet snmp)";      exit $UNKNOWN; }
command -v snmpbulkwalk >/dev/null 2>&1 || { echo "UNKNOWN - snmpbulkwalk introuvable (paquet snmp)"; exit $UNKNOWN; }
[[ "$unite" != "%" && "$unite" != "Mb" ]] && { echo "UNKNOWN - Unité invalide (-U) : % ou Mb"; exit $UNKNOWN; }
for s in "$seuil_warning" "$seuil_critical"; do
    [[ -n "$s" && ! "$s" =~ ^[0-9]+([.][0-9]+)?$ ]] && { echo "UNKNOWN - Seuil non numérique : ${s}"; exit $UNKNOWN; }
done

vitesse_forcee_in=""
vitesse_forcee_out=""
if [[ -n "$vitesse_forcee" ]]; then
    [[ ! "$vitesse_forcee" =~ ^[0-9]+([.][0-9]+)?(:[0-9]+([.][0-9]+)?)?$ ]] \
        && { echo "UNKNOWN - Vitesse invalide (-S) : descendant[:montant] en Mbit/s"; exit $UNKNOWN; }
    vitesse_forcee_in="${vitesse_forcee%%:*}"
    vitesse_forcee_out="${vitesse_forcee##*:}"
fi

# Identifiants dans un snmp.conf privé : absents de la liste des processus
dossier_snmp=$(mktemp -d) || { echo "UNKNOWN - mktemp impossible"; exit $UNKNOWN; }
trap 'rm -rf "$dossier_snmp"' EXIT
export SNMPCONFPATH="$dossier_snmp"

# Paramètres d'authentification communs à toutes les requêtes
case "$version" in
    2c|2|1)
        [[ "$version" == "2" ]] && version="2c"
        snmp_args=(-v "$version")
        printf 'defCommunity "%s"\n' "$communaute" > "${dossier_snmp}/snmp.conf"
        ;;
    3)
        [[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur SNMPv3 manquant (-u)"; exit $UNKNOWN; }
        snmp_args=(-v 3 -l "$niveau" -u "$utilisateur")
        case "$niveau" in
            authPriv)
                [[ -z "$mdp_auth" || -z "$mdp_chiffrement" ]] \
                    && { echo "UNKNOWN - authPriv exige -A et -X"; exit $UNKNOWN; }
                snmp_args+=(-a "$proto_auth" -x "$proto_chiffrement")
                printf 'defAuthPassphrase "%s"\ndefPrivPassphrase "%s"\n' "$mdp_auth" "$mdp_chiffrement" > "${dossier_snmp}/snmp.conf" ;;
            authNoPriv)
                [[ -z "$mdp_auth" ]] && { echo "UNKNOWN - authNoPriv exige -A"; exit $UNKNOWN; }
                snmp_args+=(-a "$proto_auth")
                printf 'defAuthPassphrase "%s"\n' "$mdp_auth" > "${dossier_snmp}/snmp.conf" ;;
            noAuthNoPriv) ;;
            *) echo "UNKNOWN - Niveau de sécurité invalide (-L) : ${niveau}"; exit $UNKNOWN ;;
        esac
        ;;
    *) echo "UNKNOWN - Version SNMP invalide (-v) : ${version}"; exit $UNKNOWN ;;
esac
snmp_args+=(-t "$delai" -r 1)

# Parcourt une colonne et renvoie « index<TAB>valeur », guillemets retirés
lire_colonne() {
    local oid="$1"
    snmpbulkwalk "${snmp_args[@]}" -Oeqn "$hote" "$oid" 2>/dev/null \
        | sed -E "s|^\.?${oid//./\\.}\.([0-9]+) ?|\1\t|; s/\"//g" \
        | grep -E $'^[0-9]+\t'
}

# Joignabilité d'abord : distingue un équipement muet (ou identifiants refusés) d'une interface absente
erreur=$(snmpget "${snmp_args[@]}" -Oqv "$hote" 1.3.6.1.2.1.1.3.0 2>&1 >/dev/null)
if [[ $? -ne 0 ]]; then
    echo "CRITICAL - ${hote} ne répond pas en SNMP v${version} (${erreur:-aucune réponse})"
    exit $CRITICAL
fi

noms=$(lire_colonne "$OID_IFNAME")
[[ -z "$noms" ]] && noms=$(lire_colonne "$OID_IFDESCR")
[[ -z "$noms" ]] && { echo "UNKNOWN - Aucune interface publiée dans l'IF-MIB de ${hote}"; exit $UNKNOWN; }

if [[ -n "$motif" ]]; then
    selection=$(awk -F'\t' -v m="$motif" '$2 ~ m' <<< "$noms")
    [[ -z "$selection" ]] && { echo "UNKNOWN - Aucune interface ne correspond à '${motif}' sur ${hote}"; exit $UNKNOWN; }
else
    selection="$noms"
fi

mkdir -p "$REPERTOIRE_CACHE" 2>/dev/null
[[ -w "$REPERTOIRE_CACHE" ]] || REPERTOIRE_CACHE="${TMPDIR:-/tmp}"
prefixe_cache="${REPERTOIRE_CACHE}/trafic_snmp_$(echo "$hote" | tr -c 'a-zA-Z0-9.' '_')"

etat_global=$OK
nb_mesurees=0
nb_premieres=0
nb_inactives=0
nb_sans_vitesse=0
resume_alertes=""
details=""
perfdata=""

# Remonte l'état global au pire rencontré (UNKNOWN ne masque pas un CRITICAL)
aggraver() {
    local e="$1"
    if [[ $e -eq $CRITICAL ]]; then etat_global=$CRITICAL
    elif [[ $e -eq $WARNING && $etat_global -ne $CRITICAL ]]; then etat_global=$WARNING
    elif [[ $e -eq $UNKNOWN && $etat_global -eq $OK ]]; then etat_global=$UNKNOWN
    fi
}

# Renvoie l'état (0/1/2) d'une valeur face aux seuils ; vide = pas de seuil
evaluer() {
    local v="$1"
    [[ -z "$v" ]] && { echo $OK; return; }
    awk -v v="$v" -v w="$seuil_warning" -v c="$seuil_critical" \
        'BEGIN { if (c != "" && v >= c) print 2; else if (w != "" && v >= w) print 1; else print 0 }'
}

# Débit en bit/s entre deux relevés ; les compteurs 32 bits rebouclent, un 64 bits qui recule = redémarrage
calculer_debit() {
    local actuel="$1" precedent="$2" ecart="$3" bits="$4"
    awk -v a="$actuel" -v p="$precedent" -v t="$ecart" -v b="$bits" 'BEGIN {
        d = a - p
        if (d < 0) { if (b == 32) d += 4294967296; else exit 1 }
        printf "%.0f", d * 8 / t
    }'
}

while IFS=$'\t' read -r index nom; do
    reponse=$(snmpget "${snmp_args[@]}" -Oeqv "$hote" \
        "${OID_ADMIN}.${index}" "${OID_OPER}.${index}" "${OID_VITESSE_HAUTE}.${index}" \
        "${OID_HC_IN}.${index}" "${OID_HC_OUT}.${index}" "${OID_IFALIAS}.${index}" 2>/dev/null)
    maintenant=$(date +%s)
    mapfile -t valeurs <<< "${reponse//\"/}"
    admin="${valeurs[0]:-}"
    oper="${valeurs[1]:-}"
    vitesse="${valeurs[2]:-}"
    compteur_in="${valeurs[3]:-}"
    compteur_out="${valeurs[4]:-}"
    alias="${valeurs[5]:-}"
    [[ "$alias" =~ ^No\ Such ]] && alias=""
    libelle="$nom"
    [[ -n "$alias" ]] && libelle="${nom} (${alias})"
    nom_perf=$(echo "$nom" | tr -c 'a-zA-Z0-9._-' '_' | sed 's/_$//')

    # Interface désactivée volontairement : ni débit ni alerte
    if [[ "$admin" != "1" ]]; then
        nb_inactives=$((nb_inactives + 1))
        continue
    fi

    if [[ "$oper" != "1" ]]; then
        if [[ $ignorer_sans_lien -eq 1 ]]; then
            nb_inactives=$((nb_inactives + 1))
            continue
        fi
        aggraver $CRITICAL
        resume_alertes+="${libelle} sans lien, "
        details+=$'\n'"CRITICAL - ${libelle} : activée mais sans lien (ifOperStatus=${oper})"
        continue
    fi

    bits=64
    if ! [[ "$compteur_in" =~ ^[0-9]+$ && "$compteur_out" =~ ^[0-9]+$ ]]; then
        # Agent sans ifXTable (SNMPv1, vieux matériel) : compteurs 32 bits
        mapfile -t valeurs <<< "$(snmpget "${snmp_args[@]}" -Oqv "$hote" \
            "${OID_IN_32}.${index}" "${OID_OUT_32}.${index}" 2>/dev/null)"
        compteur_in="${valeurs[0]:-}"
        compteur_out="${valeurs[1]:-}"
        bits=32
    fi
    if ! [[ "$compteur_in" =~ ^[0-9]+$ && "$compteur_out" =~ ^[0-9]+$ ]]; then
        aggraver $UNKNOWN
        details+=$'\n'"UNKNOWN - ${libelle} : compteurs d'octets illisibles"
        continue
    fi

    # Vitesse en Mbit/s par sens : -S prime sur ifHighSpeed (0 = inconnue, fréquent sur bridge/VLAN/wlan)
    vitesse_in=""
    vitesse_out=""
    if [[ -n "$vitesse_forcee_in" ]]; then
        vitesse_in="$vitesse_forcee_in"
        vitesse_out="$vitesse_forcee_out"
    elif [[ "$vitesse" =~ ^[0-9]+$ && "$vitesse" -gt 0 ]]; then
        vitesse_in="$vitesse"
        vitesse_out="$vitesse"
    else
        nb_sans_vitesse=$((nb_sans_vitesse + 1))
    fi

    fichier_cache="${prefixe_cache}_${index}.dat"
    date_prec="" ; in_prec="" ; out_prec="" ; nom_prec=""
    [[ -r "$fichier_cache" ]] && read -r date_prec in_prec out_prec nom_prec < "$fichier_cache"
    # Deux passages dans la même seconde (check forcé) : on garde le relevé de référence
    [[ "$date_prec" != "$maintenant" ]] \
        && printf '%s %s %s %s\n' "$maintenant" "$compteur_in" "$compteur_out" "$nom" > "$fichier_cache" 2>/dev/null

    # Un ifIndex réattribué à une autre interface après redémarrage fausserait le calcul
    if [[ -z "$date_prec" || "$nom_prec" != "$nom" ]]; then
        nb_premieres=$((nb_premieres + 1))
        continue
    fi
    ecart=$((maintenant - date_prec))
    if [[ $ecart -le 0 ]]; then
        nb_premieres=$((nb_premieres + 1))
        continue
    fi

    if ! debit_in=$(calculer_debit "$compteur_in" "$in_prec" "$ecart" "$bits") \
       || ! debit_out=$(calculer_debit "$compteur_out" "$out_prec" "$ecart" "$bits"); then
        nb_premieres=$((nb_premieres + 1))
        continue
    fi
    nb_mesurees=$((nb_mesurees + 1))

    mb_in=$(awk -v d="$debit_in" 'BEGIN { printf "%.2f", d / 1000000 }')
    mb_out=$(awk -v d="$debit_out" 'BEGIN { printf "%.2f", d / 1000000 }')
    pct_in=""
    pct_out=""
    [[ -n "$vitesse_in"  ]] && pct_in=$(awk -v d="$debit_in" -v v="$vitesse_in" 'BEGIN { printf "%.1f", d / (v * 10000) }')
    [[ -n "$vitesse_out" ]] && pct_out=$(awk -v d="$debit_out" -v v="$vitesse_out" 'BEGIN { printf "%.1f", d / (v * 10000) }')

    # Seuils du perfdata ramenés en bit/s, unité unique des graphes
    if [[ "$unite" == "%" ]]; then
        etat_in=$(evaluer "$pct_in")
        etat_out=$(evaluer "$pct_out")
        seuils_perf() {
            local v="$1" s
            for s in "$seuil_warning" "$seuil_critical"; do
                [[ -n "$s" && -n "$v" ]] && awk -v s="$s" -v v="$v" 'BEGIN { printf "%.0f", s * v * 10000 }'
                printf ';'
            done
        }
    else
        etat_in=$(evaluer "$mb_in")
        etat_out=$(evaluer "$mb_out")
        seuils_perf() {
            local s
            for s in "$seuil_warning" "$seuil_critical"; do
                [[ -n "$s" ]] && awk -v s="$s" 'BEGIN { printf "%.0f", s * 1000000 }'
                printf ';'
            done
        }
    fi
    max_in=""
    max_out=""
    [[ -n "$vitesse_in"  ]] && max_in=$(awk -v v="$vitesse_in" 'BEGIN { printf "%.0f", v * 1000000 }')
    [[ -n "$vitesse_out" ]] && max_out=$(awk -v v="$vitesse_out" 'BEGIN { printf "%.0f", v * 1000000 }')
    perfdata+=" 'traffic_in_${nom_perf}'=${debit_in}b/s;$(seuils_perf "$vitesse_in")0;${max_in}"
    perfdata+=" 'traffic_out_${nom_perf}'=${debit_out}b/s;$(seuils_perf "$vitesse_out")0;${max_out}"

    texte_in="${mb_in} Mb/s"
    texte_out="${mb_out} Mb/s"
    [[ -n "$pct_in"  ]] && texte_in+=" (${pct_in}%)"
    [[ -n "$pct_out" ]] && texte_out+=" (${pct_out}%)"
    etat_if=$(( etat_in > etat_out ? etat_in : etat_out ))
    aggraver "$etat_if"
    case $etat_if in
        2) mot="CRITICAL" ;;
        1) mot="WARNING" ;;
        *) mot="OK" ;;
    esac
    [[ $etat_if -ne $OK ]] && resume_alertes+="${libelle} entrée ${texte_in} sortie ${texte_out}, "
    details+=$'\n'"${mot} - ${libelle} : entrée ${texte_in}, sortie ${texte_out}"
done <<< "$selection"

# Seuils en % sans vitesse connue : on le signale plutôt que de rester vert en silence
if [[ $nb_sans_vitesse -gt 0 && "$unite" == "%" && -n "$seuil_warning$seuil_critical" ]]; then
    details+=$'\n'"Note : vitesse inconnue (ifHighSpeed=0) sur ${nb_sans_vitesse} interface(s), seuils en % non évalués — utiliser -S ou -U Mb"
fi

case $etat_global in
    2) mot_global="CRITICAL" ;;
    1) mot_global="WARNING" ;;
    3) mot_global="UNKNOWN" ;;
    *) mot_global="OK" ;;
esac

if [[ $nb_mesurees -eq 0 && -z "$resume_alertes" ]]; then
    if [[ $nb_premieres -gt 0 ]]; then
        echo "UNKNOWN - ${hote} : premier relevé de ${nb_premieres} interface(s), débits disponibles au prochain passage${details}"
    else
        echo "UNKNOWN - ${hote} : aucune interface active parmi la sélection (${nb_inactives} désactivée(s) ou sans lien)${details}"
    fi
    exit $UNKNOWN
fi

if [[ -n "$resume_alertes" ]]; then
    resume="${resume_alertes%, }"
elif [[ $(grep -c . <<< "${details#$'\n'}") -eq 1 ]]; then
    resume="${details#$'\n'OK - }"
    details=""
else
    resume="${nb_mesurees} interface(s) sous les seuils"
fi
[[ $nb_premieres -gt 0 ]] && resume+=" — ${nb_premieres} en premier relevé"

echo "${mot_global} - ${resume} |${perfdata}${details}"
exit $etat_global
