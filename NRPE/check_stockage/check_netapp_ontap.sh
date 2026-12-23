#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_netapp_ontap.sh
# Description : Supervise une baie NetApp ONTAP via son API REST : occupation
#               des agrégats et des volumes, santé des relations SnapMirror et
#               disques en panne ou de secours
# Date        : 2026-12-23
# Version     : 1.1
# Usage       : ./check_netapp_ontap.sh -H <baie> -u <utilisateur> -p <motdepasse>
#               -m <agregats|volumes|snapmirror|disques> [-f <regex>] [-w <warn>]
#               [-c <crit>] [-l <libelle>] [-k] [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3

hote=""
utilisateur=""
motdepasse=""
mode=""
filtre=""
seuil_warning=""
seuil_critical=""
libelle=""
ignorer_certificat=0
delai=30

# Option de curl lue par --config : son contenu n'apparaît pas dans la liste des processus
option_curl() {
    local valeur=${2//\\/\\\\}
    printf '%s = "%s"\n' "$1" "${valeur//\"/\\\"}"
}

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") -H <baie> -u <utilisateur> -p <motdepasse> -m <mode> [options]

  -H  Adresse de la baie ou du cluster ONTAP (obligatoire)
  -u  Utilisateur (obligatoire)
  -p  Mot de passe (obligatoire)
  -m  Mode (obligatoire) :
        agregats   occupation de l'agrégat le plus rempli, en pourcentage
        volumes    occupation du volume le plus rempli, en pourcentage
        snapmirror relations de réplication en échec ou en retard
        disques    disques en panne et disques de secours disponibles
  -f  Ne considérer que les objets dont le nom correspond à cette regex
  -w  Seuil warning
  -c  Seuil critical
  -l  Libellé affiché dans la sortie
  -k  Accepter un certificat non vérifiable
  -t  Délai maximum en secondes (défaut 30)
AIDE
}

while getopts "H:u:p:m:f:w:c:l:t:kh" opt; do
    case $opt in
        H) hote="$OPTARG" ;;
        u) utilisateur="$OPTARG" ;;
        p) motdepasse="$OPTARG" ;;
        m) mode="$OPTARG" ;;
        f) filtre="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        k) ignorer_certificat=1 ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

[[ -z "$hote"        ]] && { echo "UNKNOWN - Baie manquante (-H)";        exit $UNKNOWN; }
[[ -z "$utilisateur" ]] && { echo "UNKNOWN - Utilisateur manquant (-u)";  exit $UNKNOWN; }
[[ -z "$motdepasse"  ]] && { echo "UNKNOWN - Mot de passe manquant (-p)"; exit $UNKNOWN; }
[[ -z "$mode"        ]] && { echo "UNKNOWN - Mode manquant (-m)";         exit $UNKNOWN; }
command -v jq >/dev/null 2>&1 || { echo "UNKNOWN - jq est requis"; exit $UNKNOWN; }
[[ -z "$libelle" ]] && libelle="NetApp"

arguments=(-s -S --max-time "$delai" -H "Accept: application/json")
[[ $ignorer_certificat -eq 1 ]] && arguments+=(-k)

interroger() {
    curl "${arguments[@]}" --config <(option_curl user "${utilisateur}:${motdepasse}") "https://${hote}/api$1" 2>/dev/null
}

verifier() {
    local reponse="$1"
    if [[ -z "$reponse" ]] || ! echo "$reponse" | jq -e . >/dev/null 2>&1; then
        echo "CRITICAL - ${libelle} : baie injoignable ou identifiants refusés sur ${hote}"
        exit $CRITICAL
    fi
    if [[ "$(echo "$reponse" | jq -r '.error.message // empty')" != "" ]]; then
        echo "CRITICAL - ${libelle} : $(echo "$reponse" | jq -r '.error.message' | cut -c1-140)"
        exit $CRITICAL
    fi
}

# Retient l'objet le plus rempli d'une liste « nom<TAB>taux »
plus_rempli() {
    awk -F'\t' -v filtre="$filtre" '
        { if (filtre != "" && $1 !~ filtre) next
          n++
          if (n == 1 || $2 > pire) { pire = $2; nom = $1 } }
        END { printf "%s\t%.1f\t%d", nom, pire, n }'
}

case "$mode" in
    agregats|volumes)
        [[ -z "$seuil_warning"  ]] && seuil_warning=85
        [[ -z "$seuil_critical" ]] && seuil_critical=95
        if [[ "$mode" == "agregats" ]]; then
            reponse=$(interroger "/storage/aggregates?fields=name,space.block_storage.used,space.block_storage.size&return_records=true&max_records=500")
            verifier "$reponse"
            lignes=$(echo "$reponse" | jq -r '.records[]? |
                select((.space.block_storage.size // 0) > 0) |
                [ .name, ((.space.block_storage.used // 0) * 100 / (.space.block_storage.size // 1)) ] | @tsv')
            sujet="agrégat"
        else
            reponse=$(interroger "/storage/volumes?fields=name,space.used,space.size&return_records=true&max_records=1000")
            verifier "$reponse"
            lignes=$(echo "$reponse" | jq -r '.records[]? |
                select((.space.size // 0) > 0) |
                [ .name, ((.space.used // 0) * 100 / (.space.size // 1)) ] | @tsv')
            sujet="volume"
        fi
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : aucun ${sujet} retourné"; exit $UNKNOWN; }

        IFS=$'\t' read -r nom taux nombre <<< "$(echo "$lignes" | plus_rempli)"
        [[ "${nombre:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucun ${sujet} ne correspond au filtre"; exit $UNKNOWN; }

        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'objets'=${nombre};;;0"
        if awk -v v="$taux" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
            echo "CRITICAL - ${libelle} : ${sujet} ${nom} occupé à ${taux}% | ${perfdata}"; exit $CRITICAL
        elif awk -v v="$taux" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${sujet} ${nom} occupé à ${taux}% | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${nombre} ${sujet}(s), plus rempli ${nom} à ${taux}% | ${perfdata}"
        exit $OK
        ;;

    snapmirror)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/snapmirror/relationships?fields=state,healthy,destination.path,lag_time&return_records=true&max_records=500")
        verifier "$reponse"

        total=$(echo "$reponse" | jq -r '[.records[]?] | length')
        [[ "${total:-0}" -eq 0 ]] && { echo "UNKNOWN - ${libelle} : aucune relation SnapMirror"; exit $UNKNOWN; }
        en_defaut=$(echo "$reponse" | jq -r '[.records[]? | select(.healthy == false)] | length')
        noms=$(echo "$reponse" | jq -r '[.records[]? | select(.healthy == false) | (.destination.path // "?") + "(" + (.state // "?") + ")"] | join(" ")' | cut -c1-150)

        perfdata="'relations_en_defaut'=${en_defaut};${seuil_warning};${seuil_critical};0 'relations'=${total};;;0"
        if [[ "$en_defaut" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_defaut}/${total} relation(s) SnapMirror en défaut : ${noms} | ${perfdata}"; exit $CRITICAL
        elif [[ "$en_defaut" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_defaut}/${total} relation(s) SnapMirror en défaut : ${noms} | ${perfdata}"; exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} relation(s) SnapMirror saines | ${perfdata}"
        exit $OK
        ;;

    disques)
        [[ -z "$seuil_warning"  ]] && seuil_warning=1
        [[ -z "$seuil_critical" ]] && seuil_critical=1
        reponse=$(interroger "/storage/disks?fields=name,state,container_type&return_records=true&max_records=1000")
        verifier "$reponse"

        total=$(echo "$reponse" | jq -r '[.records[]?] | length')
        en_panne=$(echo "$reponse" | jq -r '[.records[]? | select(.state == "broken" or .container_type == "broken")] | length')
        secours=$(echo "$reponse" | jq -r '[.records[]? | select(.container_type == "spare")] | length')
        noms=$(echo "$reponse" | jq -r '[.records[]? | select(.state == "broken" or .container_type == "broken") | .name] | join(" ")' | cut -c1-140)

        perfdata="'disques_en_panne'=${en_panne};${seuil_warning};${seuil_critical};0 'disques_secours'=${secours};;;0 'disques'=${total};;;0"
        if [[ "$en_panne" -ge "$seuil_critical" ]]; then
            echo "CRITICAL - ${libelle} : ${en_panne} disque(s) en panne (${noms}), ${secours} de secours | ${perfdata}"; exit $CRITICAL
        elif [[ "$en_panne" -ge "$seuil_warning" ]]; then
            echo "WARNING - ${libelle} : ${en_panne} disque(s) en panne (${noms}), ${secours} de secours | ${perfdata}"; exit $WARNING
        fi
        # Sans disque de secours, la prochaine panne impose une intervention immédiate
        if [[ "${secours:-0}" -eq 0 ]]; then
            echo "WARNING - ${libelle} : ${total} disque(s) sains mais aucun disque de secours | ${perfdata}"
            exit $WARNING
        fi
        echo "OK - ${libelle} : ${total} disque(s), aucun en panne, ${secours} de secours | ${perfdata}"
        exit $OK
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (agregats, volumes, snapmirror, disques)"
        exit $UNKNOWN
        ;;
esac
