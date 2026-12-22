#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_disques.sh
# Description : Mesure les disques virtuels des domaines libvirt vus de
#               l'hôte : erreurs d'E/S retenues par QEMU, latence moyenne
#               des lectures, écritures et vidages (flush), IOPS et débit,
#               entre deux contrôles
# Date        : 2026-12-22
# Version     : 1.0
# Usage       : ./check_libvirt_disques.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <ms>] [-c <ms>] [-F <ms>] [-m <requêtes>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# La latence vue de l'hôte est celle que subit l'invité, stockage partagé et
# couche qcow2 comprises, sans agent dans la machine. Le vidage (flush) a son
# propre seuil : c'est lui qui fait attendre les commits des bases de données
# dans l'invité, et un cache d'écriture de baie dégradé se voit d'abord là.
#
# Contrôles, par disque des domaines actifs :
#   - erreur d'E/S retenue par QEMU (virsh domblkerror : plus de place,
#     erreur du support)                           → CRITICAL
#   - latence moyenne de lecture ou d'écriture ≥ -w / -c ms (défaut 50 / 200)
#   - latence moyenne de vidage ≥ -F ms (défaut 500) → WARNING
#   - en dessous de -m requêtes sur l'intervalle (défaut 20), la moyenne
#     n'est pas jugée : trois requêtes lentes ne font pas une tendance
# Premier passage : relevé seul, mesures au contrôle suivant.
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Stockage SAN, seuils resserrés :
#   ./check_libvirt_disques.sh -w 20 -c 80
#
#   --- Intégration NRPE ---
#   command[check_libvirt_disques]=/usr/lib/nagios/plugins/check_libvirt_disques.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_disques
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
readonly SEP=$'\x1f'

uri="qemu:///system"
filtre=""
exclusion=""
delai=20
lat_warning=50
lat_critical=200
lat_flush=500
min_requetes=20

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Latence moyenne lecture/écriture avant WARNING, en ms (défaut 50)
  -c  Latence moyenne lecture/écriture avant CRITICAL, en ms (défaut 200)
  -F  Latence moyenne des vidages avant WARNING, en ms (défaut 500)
  -m  Requêtes minimales sur l'intervalle pour juger une latence (défaut 20)
AIDE
}

while getopts "U:d:x:t:w:c:F:m:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) lat_warning="$OPTARG" ;;
        c) lat_critical="$OPTARG" ;;
        F) lat_flush="$OPTARG" ;;
        m) min_requetes="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v virsh >/dev/null 2>&1 || { echo "UNKNOWN - virsh introuvable (paquet libvirt-clients)"; exit $UNKNOWN; }
prefixe="libvirt ${uri}"

# Lance virsh et range sa sortie dans la variable nommée $1 ; appelée hors
# sous-shell pour que son exit termine la sonde quand le démon ne répond pas.
# LC_ALL=C.UTF-8 : virsh traduit états et messages, la sonde lit l'anglais ;
# UTF-8 et non C, sans quoi virsh mutile les noms accentués (\xff)
vs() {
    local _vs_var=$1 _vs_sortie _vs_rc
    shift
    _vs_sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" "$@" 2>&1)
    _vs_rc=$?
    if (( _vs_rc == 124 || _vs_rc == 137 )); then
        echo "CRITICAL - ${prefixe} : virsh $1 sans réponse en ${delai} s (démon libvirt bloqué)"
        exit $CRITICAL
    elif (( _vs_rc != 0 )); then
        echo "CRITICAL - ${prefixe} : virsh $1 en échec ($(grep -m1 . <<< "$_vs_sortie" | sed -E 's/^error: *//' | cut -c1-160))"
        exit $CRITICAL
    fi
    printf -v "$_vs_var" '%s' "$_vs_sortie"
}

# (variables internes préfixées : « local sortie » masquerait la variable
# du même nom de l'appelant, et printf -v écrirait dans la copie locale)

# Variante non fatale, pour une commande propre à un domaine : sortie dans
# la variable nommée $1, code retour de virsh rendu (124 = délai dépassé)
vs_doux() {
    local _vs_var=$1 _vs_sortie _vs_rc
    shift
    _vs_sortie=$(LC_ALL=C.UTF-8 timeout -k 5 "$delai" virsh -q -c "$uri" "$@" 2>&1)
    _vs_rc=$?
    printf -v "$_vs_var" '%s' "$_vs_sortie"
    return $_vs_rc
}

# Première ligne d'un message d'erreur virsh, sans le préfixe « error: »
erreur_virsh() {
    grep -m1 . <<< "$1" | sed -E 's/^error: *//' | cut -c1-160
}

# Remplit le tableau « domaines » : domaines actifs ($1 = actifs) ou tous
# ($1 = tous), filtrés par l'expression -d et l'exclusion -x
choisir_domaines() {
    local _liste _nom
    if [[ "$1" == "tous" ]]; then
        vs _liste list --all --name
    else
        vs _liste list --name
    fi
    domaines=()
    while IFS= read -r _nom; do
        [[ -z "$_nom" ]] && continue
        [[ -n "$filtre" && ! "$_nom" =~ $filtre ]] && continue
        [[ -n "$exclusion" && "$_nom" =~ $exclusion ]] && continue
        domaines+=("$_nom")
    done <<< "$_liste"
}

# Lit « domstats » (format clé=valeur, non traduit) dans le tableau
# associatif « stats », indexé « domaine:clé »
lire_domstats() {
    local _ds_sortie _ds_ligne _ds_dom=""
    vs _ds_sortie domstats "$@" "${domaines[@]}"
    while IFS= read -r _ds_ligne; do
        if [[ "$_ds_ligne" =~ ^Domain:\ \'(.*)\'$ ]]; then
            _ds_dom=${BASH_REMATCH[1]}
        elif [[ "$_ds_ligne" =~ ^[[:space:]]+([^=]+)=(.*)$ ]]; then
            stats["${_ds_dom}:${BASH_REMATCH[1]}"]=${BASH_REMATCH[2]}
        fi
    done <<< "$_ds_sortie"
}
etat=$OK
problemes=()

# Élève l'état courant au niveau donné et mémorise le problème
signaler() {
    (( $1 > etat )) && etat=$1
    problemes+=("$2")
}

fichier_etat="/var/tmp/check_libvirt_disques_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
# Relevé précédent (compteurs cumulés) : « clé valeur » par ligne, la clé
# _horodatage donnant l'instant du relevé
declare -A ancien=() nouveau=()
[[ -r "$fichier_etat" ]] && while read -r cle valeur; do [[ -n "$cle" ]] && ancien[$cle]=$valeur; done < "$fichier_etat"
maintenant=$(date +%s)
ecart=0
[[ "${ancien[_horodatage]:-}" =~ ^[0-9]+$ ]] && ecart=$((maintenant - ancien[_horodatage]))

# Enregistre le relevé courant pour le contrôle suivant
ecrire_etat() {
    local cle
    nouveau[_horodatage]=$maintenant
    for cle in "${!nouveau[@]}"; do printf '%s %s\n' "$cle" "${nouveau[$cle]}"; done > "${fichier_etat}.$$" 2>/dev/null && mv -f "${fichier_etat}.$$" "$fichier_etat" 2>/dev/null
}

# Différence d'un compteur depuis le relevé précédent, rangée dans la
# variable nommée $1 (vide si inconnue, ou si le compteur est revenu en
# arrière : domaine redémarré) ; hors sous-shell pour garder « nouveau »
delta() {
    local _d_var=$1 _d_cle=$2 _d_val=$3
    nouveau[$_d_cle]=$_d_val
    printf -v "$_d_var" '%s' ""
    [[ -z "${ancien[$_d_cle]:-}" ]] && return 0
    (( _d_val >= ancien[$_d_cle] )) && printf -v "$_d_var" '%s' $((_d_val - ancien[$_d_cle]))
    return 0
}

choisir_domaines actifs
declare -A stats=()
(( ${#domaines[@]} > 0 )) && lire_domstats --block

iops_total=0; debit_total=0; pire=0; pire_nom=""; nb_disques=0
perf_disques=""
for dom in "${domaines[@]}"; do
    # Erreurs d'E/S retenues par QEMU sur ce domaine
    if vs_doux erreurs domblkerror "$dom"; then
        while IFS= read -r ligne; do
            [[ "$ligne" =~ ^([^:]+):\ *(.*)$ ]] || continue
            [[ "${BASH_REMATCH[2]}" == "No errors found" ]] && continue
            cause=${BASH_REMATCH[2]}
            case $cause in
                "no space") cause="plus de place sur le stockage" ;;
                "unspecified error") cause="erreur du support" ;;
            esac
            signaler $CRITICAL "${dom}/${BASH_REMATCH[1]} : erreur d'E/S (${cause})"
        done <<< "$erreurs"
    fi
    n=${stats["${dom}:block.count"]:-0}
    for (( i = 0; i < n; i++ )); do
        p="${dom}:block.${i}"
        disque=${stats["${p}.name"]:-}
        [[ -z "$disque" || -z "${stats["${p}.rd.reqs"]:-}" ]] && continue
        nb_disques=$(( nb_disques + 1 ))
        cle="${dom}/${disque}"
        delta drr "${cle}.rr" "${stats["${p}.rd.reqs"]}"
        delta drt "${cle}.rt" "${stats["${p}.rd.times"]:-0}"
        delta drb "${cle}.rb" "${stats["${p}.rd.bytes"]:-0}"
        delta dwr "${cle}.wr" "${stats["${p}.wr.reqs"]:-0}"
        delta dwt "${cle}.wt" "${stats["${p}.wr.times"]:-0}"
        delta dwb "${cle}.wb" "${stats["${p}.wr.bytes"]:-0}"
        delta dfr "${cle}.fr" "${stats["${p}.fl.reqs"]:-0}"
        delta dft "${cle}.ft" "${stats["${p}.fl.times"]:-0}"
        [[ -z "$drr" || -z "$dwr" || -z "$drt" || -z "$dwt" ]] || (( ecart <= 0 )) && continue
        iops_total=$(( iops_total + (drr + dwr) / ecart ))
        debit_total=$(( debit_total + (${drb:-0} + ${dwb:-0}) / ecart ))
        lat_l=0; lat_e=0; lat_f=0
        (( drr >= min_requetes )) && lat_l=$(( drt / drr / 1000000 ))
        (( dwr >= min_requetes )) && lat_e=$(( dwt / dwr / 1000000 ))
        [[ -n "$dfr" ]] && (( dfr >= min_requetes )) && lat_f=$(( ${dft:-0} / dfr / 1000000 ))
        for paire in "lecture:${lat_l}" "écriture:${lat_e}"; do
            sens=${paire%%:*}; lat=${paire##*:}
            (( lat > pire )) && { pire=$lat; pire_nom="${cle} en ${sens}"; }
            if (( lat >= lat_critical )); then
                signaler $CRITICAL "${cle} : ${lat} ms en ${sens} en moyenne"
            elif (( lat >= lat_warning )); then
                signaler $WARNING "${cle} : ${lat} ms en ${sens} en moyenne"
            fi
        done
        (( lat_f >= lat_flush )) && signaler $WARNING "${cle} : ${lat_f} ms par vidage (flush) en moyenne"
        nom_perf=$(tr -c 'a-zA-Z0-9_.-' '_' <<< "${dom}_${disque}"); nom_perf=${nom_perf%_}
        perf_disques+=" '${nom_perf}_latence'=$(( lat_l > lat_e ? lat_l : lat_e ))ms;${lat_warning};${lat_critical};0"
    done
done
ecrire_etat

prefixe="Disques libvirt ${uri}"
perfdata="'iops'=${iops_total};;;0 'debit'=${debit_total}B/s;;;0 'pire_latence'=${pire}ms;${lat_warning};${lat_critical};0${perf_disques}"
if [[ -z "${ancien[_horodatage]:-}" ]]; then
    texte_ok="${nb_disques} disque(s) relevé(s), mesures au prochain contrôle"
else
    texte_ok="${nb_disques} disque(s), ${iops_total} IOPS, $(( debit_total / 1048576 )) Mio/s, pire latence ${pire} ms${pire_nom:+ (${pire_nom})}"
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
