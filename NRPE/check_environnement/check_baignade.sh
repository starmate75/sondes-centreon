#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_baignade.sh
# Description : Qualité des eaux de baignade des plages d'une ou plusieurs
#               communes, d'après le contrôle sanitaire des ARS publié sur
#               baignades.sante.gouv.fr (sans clé). Par défaut, seules les
#               plages surveillées (maîtres-nageurs) ou dotées d'un poste de
#               secours sont suivies (-a pour toutes). Pour chaque plage :
#               interdiction de baignade, pollution ou anomalie signalée, et
#               dernier prélèvement comparé aux limites de l'ARS
#               (E. coli 100 et 1000 /100 mL, entérocoques 100 et 370 /100 mL
#               en mer) : au-delà de la première limite = WARNING (qualité
#               moyenne), de la seconde = CRITICAL (mauvaise), interdiction
#               = CRITICAL. Hors saison, la sonde rappelle le classement et le
#               dernier prélèvement, toujours OK.
# Date        : 2026-12-22
# Version     : 1.3
# Usage       : ./check_baignade.sh -C <insee,insee…> [-a] [-t <timeout>]
# =============================================================================
# EXEMPLES D'UTILISATION :
#
#   Plages surveillées de Clohars-Carnoët (Le Pouldu) et Guidel :
#   ./check_baignade.sh -C 29031,56078
#
#   Toutes les plages, surveillées ou non :
#   ./check_baignade.sh -C 29031,56078 -a
#
#   --- Intégration Centreon (exécution locale depuis le poller) ---
#   Commande Centreon :
#   $USER1$/check_baignade.sh -C "$_SERVICECOMMUNES$" -t "$_SERVICETIMEOUT$"
#   (macros du service, un champ vide = valeur par défaut)
#
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

# Emojis (caractères sur 4 octets) retirés de toute la sortie : la colonne
# output de centreon_storage est en utf8mb3 et le broker rejette alors tout
# le lot d'écritures en cours, pas seulement ce service
exec > >(LC_ALL=C sed 's/[\xF0-\xF4][\x80-\xBF][\x80-\xBF][\x80-\xBF]//g')
readonly SIG="https://sigmas.social.gouv.fr/server/rest/services/baignades/fra_vue_baignade/MapServer"
readonly SITE="https://baignades.sante.gouv.fr/baignades/consultSite.do"
export LC_ALL=C

afficher_aide() {
    echo "Usage : $(basename "$0") -C <insee,insee…> [-a] [-t <timeout>]"
    echo ""
    echo "  -C  Codes INSEE des communes, séparés par des virgules (obligatoire)"
    echo "  -a  Toutes les plages, pas seulement les surveillées ou avec poste de secours"
    echo "  -t  Timeout de chaque appel HTTP en secondes (défaut: 20)"
    echo "  -h  Afficher cette aide"
    exit $UNKNOWN
}

communes=""
toutes=0
timeout=20

while getopts "C:at:h" opt; do
    case $opt in
        C) communes="$OPTARG" ;;
        a) toutes=1 ;;
        t) timeout="${OPTARG:-$timeout}" ;;
        h) afficher_aide ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ "$communes" =~ ^[0-9AB]{5}(,[0-9AB]{5})*$ ]] || { echo "UNKNOWN - Codes INSEE manquants ou invalides (-C 29031,56078)"; exit $UNKNOWN; }
command -v jq &>/dev/null || { echo "UNKNOWN - la commande jq est requise"; exit $UNKNOWN; }
command -v iconv &>/dev/null || { echo "UNKNOWN - la commande iconv est requise"; exit $UNKNOWN; }

readonly BUDGET=50

# Fixe delai_curl au plus petit du timeout par appel et du temps restant
# avant BUDGET : une fiche par plage, le site du ministère lent fait sinon
# dépasser le timeout moteur de 60 s (Process Timeout sans diagnostic).
fixer_delai() {
    local reste=$(( BUDGET - SECONDS ))
    if (( reste < 2 )); then
        echo "UNKNOWN - Service du ministère trop lent : budget de ${BUDGET} s épuisé"
        exit $UNKNOWN
    fi
    delai_curl=$(( reste < timeout ? reste : timeout ))
}

liste_sql="'${communes//,/\',\'}'"
fixer_delai
sites=$(curl -s --max-time "$delai_curl" "${SIG}/6/query" --data-urlencode "where=icom in (${liste_sql})" -d 'outFields=dptddass,isite,lsite&f=json' 2>/dev/null \
    | jq -r '.features[].attributes | [.dptddass, .isite, .lsite] | join("\u001f")' 2>/dev/null)
[[ -z "$sites" ]] && { echo "UNKNOWN - Aucun site de baignade pour les communes ${communes} (ou service du ministère injoignable)"; exit $UNKNOWN; }

# Classement officiel le plus récent de chaque site (directive 2006/7/CE)
fixer_delai
classements=$(curl -s --max-time "$delai_curl" "${SIG}/5/query" --data-urlencode "where=isite in ($(cut -d$'\x1f' -f2 <<< "$sites" | sed "s/.*/'&'/" | paste -sd,))" -d 'outFields=dptddass,isite,annee,class_nat&f=json' 2>/dev/null \
    | jq -r '[.features[].attributes] | group_by(.dptddass + .isite) | map(max_by(.annee)) | .[] | "\(.dptddass)\(.isite) \(.class_nat)"' 2>/dev/null)

# Libellé d'un code de classement national
libelle_classement() {
    case $1 in
        1) echo "excellente" ;;
        2) echo "bonne" ;;
        3) echo "suffisante" ;;
        4) echo "insuffisante" ;;
        *) echo "" ;;
    esac
}

# Texte d'un bloc de la fiche entre deux commentaires HTML repères
bloc() {
    sed -n "/\*${1}\*/,/\*${2}\*/p" <<< "$fiche" | sed '/<!--/d; /-->/d; /\*\*\*\*/d; s/<[^>]*>/ /g; s/&nbsp;/ /g' \
        | tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//'
}

# Dernier prélèvement : date<US>entérocoques<US>E. coli<US>limite entéro 1<US>
# limite entéro 2<US>limite E. coli 1<US>limite E. coli 2
dernier_prelevement() {
    tr -s ' \t\r\n' ' ' <<< "$fiche" | sed 's/&lt;/</g; s/&gt;/>/g; s/&nbsp;//g' | awk '
        # Valeurs successives d un motif « <td class="…">valeur< » dans une ligne du tableau
        function cellules(ligne, motif, tab,    n, v) {
            n = 0
            while (match(ligne, motif)) {
                v = substr(ligne, RSTART, RLENGTH); sub(/^[^>]*>/, "", v); sub(/<$/, "", v)
                tab[++n] = v; ligne = substr(ligne, RSTART + RLENGTH)
            }
            return n
        }
        BEGIN { RS = "Param&egrave;tres obligatoires" }
        NR > 1 {
            split($0, parties, "Autres Param"); split(parties[1], lignes, "</tr>")
            nd = 0; delete dates
            t = lignes[1]
            while (match(t, /scope="Qualite">[^<]*</)) {
                v = substr(t, RSTART + 16, RLENGTH - 17); gsub(/ /, "", v); dates[++nd] = v; t = substr(t, RSTART + RLENGTH)
            }
            for (i in lignes) {
                if (lignes[i] ~ /rocoques/) { ne = cellules(lignes[i], "_resultat\">[^<]*<", e); cellules(lignes[i], "class=\"cellule_(paire|impaire)\">[0-9]+<", le) }
                if (lignes[i] ~ /Escherichia/) { nc = cellules(lignes[i], "_resultat\">[^<]*<", c); cellules(lignes[i], "class=\"cellule_(paire|impaire)\">[0-9]+<", lc) }
            }
            for (i = 1; i <= nd; i++) {
                if (dates[i] !~ /^[0-9][0-9]\/[0-9][0-9]\/[0-9][0-9][0-9][0-9]$/) continue
                vd = dates[i]; ve = e[i]; vc = c[i]
            }
        }
        END { if (vd != "") printf "%s\037%s\037%s\037%s\037%s\037%s\037%s\n", vd, ve, vc, le[1], le[2], lc[1], lc[2] }' \
        | sed 's/ //g'
}

# Niveau d'un résultat face à ses deux limites : 0 bon, 1 moyen, 2 mauvais
# (« <15 » = sous le seuil de détection)
niveau() {
    awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN {
        gsub(/[<>]/, "", v); if (v == "" || v !~ /^[0-9.]+$/) { print 0; exit }
        print (b != "" && v + 0 > b + 0) ? 2 : (a != "" && v + 0 > a + 0) ? 1 : 0 }'
}

annee=$(date +%Y)
aujourdhui=$(date +%Y%m%d)
etat=$OK
alertes=()
infos=()
suivies=0
illisibles=()
en_saison=0
saison=""
classes=()
while IFS=$'\x1f' read -r dept code nom; do
    [[ -z "$code" ]] && continue
    fixer_delai
    fiche=$(set -o pipefail; curl -sf --max-time "$delai_curl" "${SITE}?dptddass=${dept}&site=${dept}${code}&annee=${annee}&plv=all" 2>/dev/null | iconv -f latin1 -t utf8 2>/dev/null) \
        || { illisibles+=("$nom"); continue; }
    # Fiche absente de l'année (site fermé ou retiré du contrôle) : redirection vide
    [[ "$fiche" == *"Qualit&eacute; des eaux de baignade"* ]] || continue
    if (( ! toutes )); then
        [[ "$fiche" == *"picto/jumelle_ok"* || "$fiche" == *"picto/secour_ok"* ]] || continue
    fi
    suivies=$(( suivies + 1 ))
    nom=$(sed 's/\b\(.\)\(.*\)/\1\L\2/' <<< "$nom" | sed -E 's/\b(.)/\u\1/g; s/\b(Des|De|Du|Er|La|Le|Les)\b/\L&/g; s/^(.)/\u\1/')

    debut=$(grep -oE 'but de la saison : (&nbsp;)? *[0-9/]+' <<< "$fiche" | grep -oE '[0-9]{2}/[0-9]{2}/[0-9]{4}')
    fin=$(grep -oE 'Fin de la saison : (&nbsp;)? *[0-9/]+' <<< "$fiche" | grep -oE '[0-9]{2}/[0-9]{2}/[0-9]{4}')
    if [[ -n "$debut" && -n "$fin" ]]; then
        saison="du ${debut:0:5} au ${fin:0:5}"
        d=$(awk -F/ '{ print $3$2$1 }' <<< "$debut"); f=$(awk -F/ '{ print $3$2$1 }' <<< "$fin")
        (( aujourdhui >= d && aujourdhui <= f )) && en_saison=1
    fi

    interdiction=$(bloc INTERDICTIONS POLLUTIONS)
    pollution=$(bloc POLLUTIONS ANOMALIES)
    anomalie=$(bloc ANOMALIES PICTOGRAMMES)
    if [[ -n "$interdiction" ]]; then
        etat=$CRITICAL
        alertes+=("${nom} : BAIGNADE INTERDITE (${interdiction})")
        continue
    fi
    if [[ -n "$pollution$anomalie" ]]; then
        (( etat < WARNING )) && etat=$WARNING
        alertes+=("${nom} : $(printf '%s ' "$pollution" "$anomalie" | sed 's/ *$//')")
    fi

    classe=$(libelle_classement "$(awk -v s="${dept}${code}" '$1 == s { print $2 }' <<< "$classements")")
    [[ -n "$classe" ]] && classes+=("$classe")

    IFS=$'\x1f' read -r date_p entero ecoli le1 le2 lc1 lc2 <<< "$(dernier_prelevement)"
    if [[ -z "$date_p" ]]; then
        infos+=("${nom} : pas encore de prélèvement en ${annee}")
        continue
    fi
    n_e=$(niveau "$entero" "$le1" "$le2")
    n_c=$(niveau "$ecoli" "$lc1" "$lc2")
    n=$(( n_e > n_c ? n_e : n_c ))
    qualite=("bonne" "MOYENNE" "MAUVAISE")
    texte="${nom} : eau ${qualite[$n]} le ${date_p:0:5} (E. coli ${ecoli}, entérocoques ${entero} /100 mL)"
    if (( n > 0 )); then
        (( n > etat )) && etat=$n
        alertes+=("$texte")
    else
        infos+=("${nom} ${date_p:0:5}")
    fi
done <<< "$sites"

(( suivies == 0 )) && { echo "UNKNOWN - Aucune plage surveillée ou avec poste de secours dans les communes ${communes} (option -a pour toutes)"; exit $UNKNOWN; }

# Classement : une seule mention quand toutes les plages ont le même
resume_classes=""
if (( ${#classes[@]} > 0 )); then
    uniques=$(printf '%s\n' "${classes[@]}" | sort -u)
    if [[ $(wc -l <<< "$uniques") -eq 1 ]]; then
        resume_classes=" — classement officiel : qualité ${uniques}"
    else
        resume_classes=" — classements officiels : $(printf '%s\n' "${classes[@]}" | sort | uniq -c | awk '{ printf "%s%d %s", (NR > 1 ? ", " : ""), $1, $2 }')"
    fi
fi

if (( en_saison )); then
    contexte="saison ${saison}"
else
    contexte="hors saison (saison ${saison})"
fi
pluriel=""
(( suivies > 1 )) && pluriel="s"
details=""
(( ${#alertes[@]} > 0 )) && details=" — $(printf '%s / ' "${alertes[@]}" | sed 's| / $||')"
bons=""
(( ${#infos[@]} > 0 )) && bons=" — bonne qualité au dernier prélèvement : $(printf '%s, ' "${infos[@]}" | sed 's/, $//')"

case $etat in
    2) l="CRITICAL" ;;
    1) l="WARNING" ;;
    *) l="OK" ;;
esac
# Hors saison, un vieux prélèvement ne justifie pas une alerte
if (( ! en_saison && etat > 0 )); then
    [[ "${alertes[*]}" == *"INTERDITE"* ]] || { l="OK"; etat=$OK; }
fi
if (( ${#illisibles[@]} > 0 )); then
    details+=" — fiche(s) sans réponse : $(printf '%s, ' "${illisibles[@]}" | sed 's/, $//')"
    (( etat == OK && en_saison )) && { l="UNKNOWN"; etat=$UNKNOWN; }
fi
echo "${l} - ${suivies} plage${pluriel} suivie${pluriel}, ${contexte}${details}${bons}${resume_classes} | 'plages'=${suivies};;;0 'alertes'=${#alertes[@]};;;0"
exit "$etat"
