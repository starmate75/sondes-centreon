#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_sewan_postes_dect.sh
# Description : Comptes DECT d'une organisation Sewan enregistrés ou non. Ce ne
#               sont pas les combinés qui s'enregistrent mais leur borne maître,
#               au nom de chaque compte : un combiné éteint, déchargé ou hors de
#               portée reste enregistré, et l'API ne voit donc jamais la présence
#               d'un combiné. Un compte DECT non enregistré signale une borne
#               tombée ou un compte absent de la configuration de la borne. Chaque
#               compte enregistré est rattaché à sa borne (MAC portée par l'agent
#               SIP) ; l'état des bornes elles-mêmes relève de
#               check_sewan_postes_bornes_dect.sh. Le parc DECT est isolé par un motif
#               appliqué au modèle d'appareil (-m). Lit l'instantané produit par
#               collecte_sewan_endpoints.sh, sans appel API.
# Date        : 2026-12-22
# Version     : 1.5
# Usage       : ./check_sewan_postes_dect.sh [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-m <motif>] [-P] [-F <min>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Parc DECT de l'organisation par défaut :
#   ./check_sewan_postes_dect.sh
#
#   Alerte dès 1 compte DECT non enregistré, critique à partir de 5 :
#   ./check_sewan_postes_dect.sh -w 1 -c 5
#
#   Parc Spectralink au lieu du motif par défaut :
#   ./check_sewan_postes_dect.sh -m 'Spectralink|IP-DECT'
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_sewan_postes_dect.sh -o $_HOSTSEWANORGID$ -w $ARG1$ -c $ARG2$
# =============================================================================

# Formats numériques forcés en C : en locale française, printf et awk
# produiraient une virgule décimale, illisible pour les perfdata Centreon.
export LC_ALL=C

readonly CONF_DEFAUT="/etc/centreon/sewan_credentials.conf"
readonly REP_CACHE_DEFAUT="/var/lib/centreon/sewan"
readonly FRAICHEUR_DEFAUT=30
readonly MAX_DETAIL=15
readonly STATE_OK=0
readonly STATE_WARNING=1
readonly STATE_CRITICAL=2
readonly STATE_UNKNOWN=3
readonly PLAGE_DEFAUT="08:00-20:00"
readonly JOURS_DEFAUT="1-6"
# Au-delà, le verdict porterait sur une minorité du parc.
readonly NON_COLLECTES_MAX_DEFAUT=20
# Seuils en part des comptes DECT d'un même site : une borne tombée les emporte tous.
readonly SEUIL_W_DEFAUT=50
readonly SEUIL_C_DEFAUT=70
readonly MINIMUM_SITE_DEFAUT=1
# Couvre les gammes courantes : Yealink W5x/W7x/W80/W90, Gigaset, Spectralink, mention
# DECT explicite. Les limites de mot évitent de rater un modèle suivi de son type
# ("Yealink W80B phone") et de confondre avec un poste filaire ("Yealink T54W").
readonly MOTIF_DECT_DEFAUT="DECT|\\bW[0-9]{2,3}[A-Z]?\\b|Gigaset|Spectralink"

afficher_aide() {
    echo "Usage : $(basename "$0") [-o <organizationId>] [-d <rep>] [-w <n>] [-c <n>] [-m <motif>] [-P] [-F <min>]"
    echo ""
    echo "  -o  UUID de l'organisation Sewan (défaut: SEWAN_ORGANISATION_ID du fichier de conf)"
    echo "  -C  Fichier de credentials (défaut: ${CONF_DEFAUT})"
    echo "  -d  Répertoire du cache (défaut: ${REP_CACHE_DEFAUT})"
    echo "  -w  Part en % des comptes DECT d'un site non enregistrés -> WARNING (défaut: ${SEUIL_W_DEFAUT})"
    echo "  -c  Part en % des comptes DECT d'un site non enregistrés -> CRITICAL (défaut: ${SEUIL_C_DEFAUT})"
    echo "  -M  Nombre de comptes DECT minimum sur un site pour rendre un verdict (défaut: ${MINIMUM_SITE_DEFAUT})"
    echo "  -m  Motif (regex) identifiant un appareil DECT (défaut: ${MOTIF_DECT_DEFAUT})"
    echo "  -I  Inclure les comptes désactivés (exclus par défaut : coupure voulue, pas une panne)"
    echo "  -F  Âge max de l'instantané en minutes (défaut: ${FRAICHEUR_DEFAUT})"
    echo "  -N  Part maximale en % de comptes non collectés avant UNKNOWN (défaut: ${NON_COLLECTES_MAX_DEFAUT})"
    echo "  -O  Plage d'activité HH:MM-HH:MM, heure locale du poller (défaut: ${PLAGE_DEFAUT})"
    echo "  -J  Jours d'activité, 1 = lundi … 7 = dimanche, ex. 1-6 ou 1-5,7 (défaut: ${JOURS_DEFAUT})"
    echo "      Hors plage, WARNING et CRITICAL sont ramenés à OK ; -O 00:00-24:00 surveille en continu"
    echo "  -h  Afficher cette aide"
    echo ""
    echo "Codes de retour :"
    echo "  0 = OK       Tous les comptes DECT sont enregistrés par leur borne"
    echo "  1 = WARNING  Comptes DECT non enregistrés au-dessus du seuil -w"
    echo "  2 = CRITICAL Comptes DECT non enregistrés au-dessus du seuil -c"
    echo ""
    echo "La présence d'un combiné n'est pas visible : l'enregistrement est tenu par la borne."
    echo "  3 = UNKNOWN  Instantané absent, périmé ou illisible"
    exit 0
}

fichier_conf="$CONF_DEFAUT"
organisation=""
rep_cache="$REP_CACHE_DEFAUT"
fraicheur_max="$FRAICHEUR_DEFAUT"
seuil_warning="$SEUIL_W_DEFAUT"
seuil_critical="$SEUIL_C_DEFAUT"
minimum_site="$MINIMUM_SITE_DEFAUT"
inclure_inactifs=0
motif_dect="$MOTIF_DECT_DEFAUT"

non_collectes_max="$NON_COLLECTES_MAX_DEFAUT"
plage_activite="$PLAGE_DEFAUT"
jours_activite="$JOURS_DEFAUT"
while getopts "N:O:J:o:C:d:w:c:F:M:m:Ih" opt; do
    case $opt in
        o) organisation="$OPTARG" ;;
        C) fichier_conf="$OPTARG" ;;
        d) rep_cache="${OPTARG%/}" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        F) fraicheur_max="$OPTARG" ;;
        M) minimum_site="$OPTARG" ;;
        I) inclure_inactifs=1 ;;
        m) motif_dect="$OPTARG" ;;
        N) non_collectes_max="$OPTARG" ;;
        O) plage_activite="$OPTARG" ;;
        J) jours_activite="$OPTARG" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide : -${OPTARG}"; exit $STATE_UNKNOWN ;;
    esac
done

# Postes eteints le soir, magasin ferme : hors plage, un site entier non enregistre n est
# pas une panne. Le verdict par site rend ce garde-fou indispensable — un magasin ferme
# atteint 100 % de postes muets, soit un CRITICAL garanti chaque nuit.
if [[ ! "$plage_activite" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]-(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$ ]]; then
    echo "UNKNOWN - Plage d'activité invalide (-O) : ${plage_activite}"
    exit $STATE_UNKNOWN
fi
if [[ ! "$jours_activite" =~ ^[1-7](-[1-7])?(,[1-7](-[1-7])?)*$ ]]; then
    echo "UNKNOWN - Jours d'activité invalides (-J) : ${jours_activite}"
    exit $STATE_UNKNOWN
fi
debut_plage="${plage_activite%-*}"
fin_plage="${plage_activite#*-}"
debut_plage=$(( 10#${debut_plage%:*} * 60 + 10#${debut_plage#*:} ))
fin_plage=$(( 10#${fin_plage%:*} * 60 + 10#${fin_plage#*:} ))
jours_retenus=""
IFS=',' read -r -a morceaux_jours <<< "$jours_activite"
for morceau in "${morceaux_jours[@]}"; do
    if (( ${morceau%-*} > ${morceau#*-} )); then
        echo "UNKNOWN - Jours d'activité invalides (-J) : ${morceau} est à l'envers"
        exit $STATE_UNKNOWN
    fi
    for (( jour = ${morceau%-*}; jour <= ${morceau#*-}; jour++ )); do
        jours_retenus+="$jour"
    done
done
read -r jour_courant heure_courante minute_courante <<< "$(date '+%u %H %M')"
minutes_courantes=$(( 10#$heure_courante * 60 + 10#$minute_courante ))
hors_plage=1
if [[ "$jours_retenus" == *"$jour_courant"* ]]; then
    if (( debut_plage <= fin_plage )); then
        (( minutes_courantes >= debut_plage && minutes_courantes < fin_plage )) && hors_plage=0
    else
        (( minutes_courantes >= debut_plage || minutes_courantes < fin_plage )) && hors_plage=0
    fi
fi

# Termine sur une alerte ; hors plage d'activité elle devient OK, message et perfdata conservés
alerter() {
    local etat="$1" message="$2" libelle="WARNING"
    (( etat == STATE_CRITICAL )) && libelle="CRITICAL"
    if (( hors_plage == 1 )); then
        echo "OK - Hors plage d'activité (${plage_activite}, jours ${jours_activite}), ${libelle} non retenu : ${message}"
        exit $STATE_OK
    fi
    echo "${libelle} - ${message}"
    exit "$etat"
}

if ! command -v jq &>/dev/null; then
    echo "UNKNOWN - la commande jq est requise mais absente sur ce poller"
    exit $STATE_UNKNOWN
fi

# L'organisation peut venir du fichier de credentials plutôt que de la ligne de commande
if [[ -z "$organisation" && -r "$fichier_conf" ]]; then
    # shellcheck source=/dev/null
    source "$fichier_conf" 2>/dev/null
    organisation="${SEWAN_ORGANISATION_ID:-}"
fi
if [[ -z "$organisation" ]]; then
    echo "UNKNOWN - Organisation Sewan non précisée (-o ou SEWAN_ORGANISATION_ID)"
    exit $STATE_UNKNOWN
fi

fichier_cache="${rep_cache}/${organisation}.json"
if [[ ! -r "$fichier_cache" ]]; then
    echo "UNKNOWN - Instantané absent : ${fichier_cache} — lancer collecte_sewan_endpoints.sh -o ${organisation}"
    exit $STATE_UNKNOWN
fi
if ! jq -e '.collecte.epoch' "$fichier_cache" &>/dev/null; then
    echo "UNKNOWN - Instantané illisible ou incomplet : ${fichier_cache}"
    exit $STATE_UNKNOWN
fi

epoch_collecte=$(jq -r '.collecte.epoch' "$fichier_cache")
age_min=$(( ( $(date +%s) - epoch_collecte ) / 60 ))
if (( age_min > fraicheur_max )); then
    echo "UNKNOWN - Instantané périmé : ${age_min} min (max ${fraicheur_max}) — le collecteur ne tourne plus ?"
    exit $STATE_UNKNOWN
fi

# Un poste physique = un compte non-softphone portant au moins un appareil.
# Les comptes softphone n'ont pas de matériel : ils relèvent de check_sewan_postes_comptes_voip.
# Un compte désactivé est une coupure administrative voulue : le compter comme
# muet créerait un faux positif permanent.
# Le parc DECT est reconnu au modèle ou au type d'appareil : l'API ne porte
# aucun champ dédié, seul le libellé matériel distingue une borne d'un poste.
lignes=$(jq -r --argjson inactifs "$inclure_inactifs" --arg motif "$motif_dect" '
    .comptes[]
    | select(.detail.non_collecte != true)
    | select($inactifs == 1 or .isActive != false)
    | . as $compte
    | ((.detail.appareils // []) + (.devices // []))
      | map(((.model // .deviceModel // "") + " " + (.deviceType // "")) | gsub("^\\s+|\\s+$"; ""))
      | unique | join(" ") as $materiel
    | select($materiel | test($motif; "i"))
    | [ ($compte.voipLogin // $compte.id),
        ($compte.siteName // "site inconnu"),
        (($compte.detail.endpoints // []) | length),
        ($materiel | gsub("^\\s+|\\s+$"; "")) ]
    | map(if . == null then "" else tostring end) | join("\u001f")' "$fichier_cache" 2>/dev/null)

nb_desactives=$(jq -r --arg motif "$motif_dect" '
    [ .comptes[]
      | select(.isActive == false)
      | (((.detail.appareils // []) + (.devices // [])) | map(((.model // .deviceModel // "") + " " + (.deviceType // "")) | gsub("^\\s+|\\s+$"; "")) | unique | join(" "))
      | select(test($motif; "i")) ] | length' "$fichier_cache" 2>/dev/null)
[[ "$nb_desactives" =~ ^[0-9]+$ ]] || nb_desactives=0

# Bornes vues : MAC finale de l'agent SIP (Gigaset), ou modèle quand l'agent n'en porte
# pas (Yealink W70B), sur les seuls comptes DECT enregistrés.
nb_bornes=$(jq -r --arg motif "$motif_dect" '
    [ .comptes[]
      | select(.detail.non_collecte != true and .isActive != false)
      | select((((.detail.appareils // []) + (.devices // [])) | map((.model // .deviceModel // "") + " " + (.deviceType // "")) | join(" ")) | test($motif; "i"))
      | .siteId as $site
      | .detail.endpoints[]? | (.userAgent // "")
      | ([capture(";(?<m>[0-9A-Fa-f]{12})\\s*$") | .m] | .[0]) // ($site + " " + (split(" ")[:2] | join(" ")))
    ] | unique | length' "$fichier_cache" 2>/dev/null)
[[ "$nb_bornes" =~ ^[0-9]+$ ]] || nb_bornes=0
nb_non_collectes=$(jq '[ .comptes[] | select(.detail.non_collecte == true) ] | length' "$fichier_cache" 2>/dev/null)
[[ "$nb_non_collectes" =~ ^[0-9]+$ ]] || nb_non_collectes=0
mention_nc=""
(( nb_non_collectes > 0 )) && mention_nc=" [${nb_non_collectes} compte(s) non collecté(s), état inconnu]"

# Une collecte incomplète ne dit rien des comptes manquants : au-delà d'une part de
# comptes non détaillés, un verdict rendu sur le reste masquerait une panne réelle
# (nuit du 2026-09-12 : 38 comptes sur 43 perdus, sonde restée OK sur 3 postes).
if [[ ! "$non_collectes_max" =~ ^[0-9]+$ ]]; then
    echo "UNKNOWN - Part maximale de comptes non collectés invalide (-N) : ${non_collectes_max}"
    exit $STATE_UNKNOWN
fi
nb_comptes_instantane=$(jq '.comptes | length' "$fichier_cache" 2>/dev/null)
nb_nc_instantane=$(jq '[ .comptes[] | select(.detail.non_collecte == true) ] | length' "$fichier_cache" 2>/dev/null)
[[ "$nb_comptes_instantane" =~ ^[0-9]+$ ]] || nb_comptes_instantane=0
[[ "$nb_nc_instantane" =~ ^[0-9]+$ ]] || nb_nc_instantane=0
if (( nb_comptes_instantane > 0 )); then
    part_nc=$(( nb_nc_instantane * 100 / nb_comptes_instantane ))
    if (( part_nc > non_collectes_max )); then
        echo "UNKNOWN - Collecte incomplète : ${nb_nc_instantane}/${nb_comptes_instantane} compte(s) non collecté(s) (${part_nc}%, max ${non_collectes_max}%) — verdict impossible sur le reste du parc"
        exit $STATE_UNKNOWN
    fi
fi

nb_total=0; nb_enregistres=0; nb_muets=0
detail_muets=""; nb_aff=0
declare -A dect_par_site muets_par_site

# Separateur US (0x1f) et non tabulation : la tabulation est un caractere blanc
# d'IFS, bash fusionne donc les champs vides consecutifs et decale les colonnes.
while IFS=$'\x1f' read -r login site nb_endpoints modeles; do
    [[ -z "$login" ]] && continue
    (( nb_total++ ))
    dect_par_site[$site]=$(( ${dect_par_site[$site]:-0} + 1 ))
    if [[ "$nb_endpoints" =~ ^[0-9]+$ ]] && (( nb_endpoints > 0 )); then
        (( nb_enregistres++ ))
    else
        (( nb_muets++ ))
        muets_par_site[$site]=$(( ${muets_par_site[$site]:-0} + 1 ))
        (( nb_aff < MAX_DETAIL )) && { detail_muets+="${login}@${site}${modeles:+ (${modeles})} / "; (( nb_aff++ )); }
    fi
done <<< "$lignes"

(( nb_muets > nb_aff )) && detail_muets+="(+$(( nb_muets - nb_aff )) autres) / "

if (( nb_total == 0 )); then
    echo "UNKNOWN - Aucun compte DECT reconnu dans l'instantané avec le motif '${motif_dect}' (ajuster avec -m)${mention_nc}"
    exit $STATE_UNKNOWN
fi


# Le verdict est pris site par site : la part de comptes DECT muets sur un même site
# distingue un combiné déprovisionné d'une borne tombée, qui les emporte tous.
pire_taux=0
pire_site=""
nb_sites=0
nb_sites_degrades=0
nb_sites_coupes=0
detail_sites=""
for site in "${!dect_par_site[@]}"; do
    total_site=${dect_par_site[$site]}
    (( total_site < minimum_site )) && continue
    (( nb_sites++ ))
    muets_site=${muets_par_site[$site]:-0}
    taux_site=$(awk -v m="$muets_site" -v t="$total_site" 'BEGIN { printf "%.0f", (t > 0 ? m * 100 / t : 0) }')
    (( taux_site > pire_taux )) && { pire_taux="$taux_site"; pire_site="$site"; }
    if (( taux_site >= seuil_critical )); then
        (( nb_sites_coupes++ ))
        detail_sites+="${site} ${muets_site}/${total_site} (${taux_site}%) / "
    elif (( taux_site >= seuil_warning )); then
        (( nb_sites_degrades++ ))
        detail_sites+="${site} ${muets_site}/${total_site} (${taux_site}%) / "
    fi
done

perf="'comptes_dect'=${nb_total};;;0 'enregistres'=${nb_enregistres};;;0 'non_enregistres'=${nb_muets};;;0 'desactives'=${nb_desactives};;;0 'non_collectes'=${nb_non_collectes};;;0 'bornes_vues'=${nb_bornes};;;0 'sites'=${nb_sites};;;0 'sites_degrades'=${nb_sites_degrades};;;0 'sites_coupes'=${nb_sites_coupes};;;0 'taux_pire_site'=${pire_taux}%;${seuil_warning};${seuil_critical};0;100"

if (( nb_sites_coupes > 0 )); then
    alerter "$STATE_CRITICAL" "${nb_sites_coupes} site(s) avec au moins ${seuil_critical}% de comptes DECT non enregistrés -> ${detail_sites}${detail_muets}${mention_nc}| ${perf}"
fi
if (( nb_sites_degrades > 0 )); then
    alerter "$STATE_WARNING" "${nb_sites_degrades} site(s) avec au moins ${seuil_warning}% de comptes DECT non enregistrés -> ${detail_sites}${detail_muets}${mention_nc}| ${perf}"
fi
echo "OK - ${nb_enregistres}/${nb_total} compte(s) DECT enregistré(s) par ${nb_bornes} borne(s) sur ${nb_sites} site(s), présence des combinés non visible par l'API$( [[ -n "$pire_site" ]] && echo ", pire site ${pire_site} à ${pire_taux}%")$( (( nb_desactives > 0 )) && echo ", ${nb_desactives} compte(s) désactivé(s) hors périmètre")${mention_nc} | ${perf}"
exit $STATE_OK
