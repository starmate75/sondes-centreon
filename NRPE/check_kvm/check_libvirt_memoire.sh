#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_libvirt_memoire.sh
# Description : Mesure la mémoire vue de l'intérieur des invités par le pilote
#               de ballon virtio (sans agent ni accès réseau) : mémoire
#               utilisable, pagination vers le swap, défauts de page majeurs,
#               ballon gonflé qui étouffe l'invité, statistiques figées
# Date        : 2026-12-22
# Version     : 1.1
# Usage       : ./check_libvirt_memoire.sh [-U <uri>] [-d <regex>]
#               [-x <regex>] [-w <pct>] [-c <pct>] [-s <ko_par_s>]
#               [-t <délai>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================
# Exécution locale (NRPE) sur l'hyperviseur, compte membre du groupe libvirt.
#
# Le pilote virtio-balloon de l'invité publie ses compteurs mémoire à
# l'hyperviseur, à condition d'en avoir fixé la période
# (<memballoon><stats period='10'/>, ou virsh dommemstat --period). Une seule
# sonde, sur l'hôte, voit ainsi la mémoire de tous les invités, y compris
# ceux qu'on ne peut pas superviser de l'intérieur.
#
# Contrôles, par domaine actif dont le ballon publie ses statistiques :
#   - mémoire utilisée (disponible moins utilisable sans swap, à la manière
#     de MemAvailable) ≥ -w / -c % (défaut 90 / 95) ; si le ballon est gonflé
#     (mémoire courante < maximale), le message le dit : c'est l'hôte qui a
#     repris cette mémoire
#   - pagination de l'invité (swap_in + swap_out) ≥ -s Kio/s (défaut 64)
#     entre deux contrôles                          → WARNING
#   - statistiques plus vieilles que trois périodes : pilote du ballon
#     arrêté ou invité figé                         → WARNING
# Domaine sans période de statistiques : non mesuré (compté dans la sortie).
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Tous les domaines :
#   ./check_libvirt_memoire.sh
#
#   --- Intégration NRPE ---
#   command[check_libvirt_memoire]=/usr/lib/nagios/plugins/check_libvirt_memoire.sh
#   Commande Centreon :
#   $USER1$/check_nrpe -H $HOSTADDRESS$ -c check_libvirt_memoire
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
mem_warning=90
mem_critical=95
swap_seuil=64

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -U  URI libvirt (défaut qemu:///system)
  -d  Expression régulière des domaines à contrôler (défaut : tous)
  -x  Expression régulière des domaines à ignorer
  -t  Délai maximum de chaque appel virsh en secondes (défaut 20)
  -w  Mémoire utilisée dans l'invité avant WARNING, en % (défaut 90)
  -c  Mémoire utilisée dans l'invité avant CRITICAL, en % (défaut 95)
  -s  Pagination de l'invité (swap in + out) avant WARNING, en Kio/s (défaut 64)
AIDE
}

while getopts "U:d:x:t:w:c:s:h" opt; do
    case $opt in
        U) uri="$OPTARG" ;;
        d) filtre="$OPTARG" ;;
        x) exclusion="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        w) mem_warning="$OPTARG" ;;
        c) mem_critical="$OPTARG" ;;
        s) swap_seuil="$OPTARG" ;;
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
# Valeur d'un attribut dans la première balise <balise ...> d'un extrait XML
attribut_xml() {
    local xml=$1 balise=$2 nom=$3
    grep -oE "<${balise}( [^>]*)?/?>" <<< "$xml" | head -1 | grep -oE " ${nom}=['\"][^'\"]*['\"]" | head -1 | sed -E "s/^ ${nom}=['\"]//; s/['\"]$//"
}

# Contenu texte de la première balise <balise>…</balise> d'un extrait XML
texte_xml() {
    grep -oE "<${2}( [^>]*)?>[^<]*</${2}>" <<< "$1" | head -1 | sed -E 's/^<[^>]*>//; s/<[^>]*>$//'
}

# Convertit une quantité libvirt (valeur + unité) en Kio
en_kio() {
    local valeur=$1 unite=${2:-KiB}
    case $unite in
        b|bytes) echo $((valeur / 1024)) ;;
        k|KiB) echo "$valeur" ;;
        KB) echo $((valeur * 1000 / 1024)) ;;
        M|MiB) echo $((valeur * 1024)) ;;
        MB) echo $((valeur * 1000000 / 1024)) ;;
        G|GiB) echo $((valeur * 1048576)) ;;
        GB) echo $((valeur * 1000000000 / 1024)) ;;
        T|TiB) echo $((valeur * 1073741824)) ;;
        *) echo "$valeur" ;;
    esac
}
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

# Domaine illisible : signalé, sauf s'il vient de s'arrêter ou de disparaître
illisible() {
    grep -qiE 'domain is not running|failed to get domain|domain not found|no domain with' <<< "$2" && return
    signaler $UNKNOWN "${1} illisible ($(erreur_virsh "${2:-pas de réponse de libvirt}"))"
}

fichier_etat="/var/tmp/check_libvirt_memoire_$(id -u)_$(tr -c 'a-zA-Z0-9' '_' <<< "$uri").etat"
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
(( ${#domaines[@]} > 0 )) && lire_domstats --balloon

mesures=0; sans_stats=0; pire=0; pire_nom=""; perf_domaines=""
for dom in "${domaines[@]}"; do
    dispo=${stats["${dom}:balloon.available"]:-}
    utilisable=${stats["${dom}:balloon.usable"]:-}
    maj=${stats["${dom}:balloon.last-update"]:-0}
    if [[ -z "$dispo" || -z "$utilisable" ]] || (( maj == 0 || dispo == 0 )); then
        sans_stats=$(( sans_stats + 1 ))
        continue
    fi
    # Période des statistiques : un relevé plus vieux que trois périodes est figé
    vs_doux xml dumpxml "$dom" || { illisible "$dom" "$xml"; continue; }
    periode=$(attribut_xml "$(sed -n '/<memballoon/,/<\/memballoon>/p' <<< "$xml")" stats period)
    if [[ -z "$periode" || "$periode" == "0" ]]; then
        sans_stats=$(( sans_stats + 1 ))
        continue
    fi
    age=$(( maintenant - maj ))
    if (( age > 3 * periode && age > 60 )); then
        signaler $WARNING "${dom} : statistiques mémoire figées depuis ${age} s (pilote virtio-balloon arrêté, ou invité bloqué)"
        continue
    fi
    mesures=$(( mesures + 1 ))
    pct=$(( (dispo - utilisable) * 100 / dispo ))
    (( pct > pire )) && { pire=$pct; pire_nom=$dom; }
    courant=${stats["${dom}:balloon.current"]:-0}
    maxi=${stats["${dom}:balloon.maximum"]:-0}
    precision=""
    (( courant < maxi )) && precision=", ballon gonflé : $(( courant / 1024 )) Mio laissés sur $(( maxi / 1024 )) Mio"
    if (( pct >= mem_critical )); then
        signaler $CRITICAL "${dom} : mémoire utilisée à ${pct} % dans l'invité (reste $(( utilisable / 1024 )) Mio${precision})"
    elif (( pct >= mem_warning )); then
        signaler $WARNING "${dom} : mémoire utilisée à ${pct} % dans l'invité (reste $(( utilisable / 1024 )) Mio${precision})"
    fi
    delta dsi "${dom}.swap_in" "${stats["${dom}:balloon.swap_in"]:-0}"
    delta dso "${dom}.swap_out" "${stats["${dom}:balloon.swap_out"]:-0}"
    taux=""
    if [[ -n "$dsi" && -n "$dso" ]] && (( ecart > 0 )); then
        taux=$(( (dsi + dso) / ecart ))
        (( taux >= swap_seuil )) && signaler $WARNING "${dom} : l'invité pagine sur son swap (${taux} Kio/s)"
    fi
    nom_perf=$(tr -c 'a-zA-Z0-9_.-' '_' <<< "$dom"); nom_perf=${nom_perf%_}
    perf_domaines+=" '${nom_perf}_memoire'=${pct}%;${mem_warning};${mem_critical};0;100"
    [[ -n "$taux" ]] && perf_domaines+=" '${nom_perf}_pagination'=${taux}KB/s;${swap_seuil};;0"
done
ecrire_etat

(( mesures == 0 && sans_stats > 0 && etat == OK )) && signaler $UNKNOWN "aucun des ${sans_stats} domaine(s) actif(s) ne publie de statistiques mémoire (période du ballon non fixée : virsh dommemstat --period)"
prefixe="Mémoire des invités ${uri}"
perfdata="'pire_memoire'=${pire}%;${mem_warning};${mem_critical};0;100 'sans_statistiques'=${sans_stats};;;0${perf_domaines}"
texte_ok="${mesures} domaine(s) mesuré(s), pire ${pire} %${pire_nom:+ (${pire_nom})}"
(( sans_stats > 0 )) && texte_ok+=", ${sans_stats} sans statistiques de ballon (période non fixée)"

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
