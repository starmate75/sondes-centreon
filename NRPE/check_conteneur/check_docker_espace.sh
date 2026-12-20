#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : check_docker_espace.sh
# Description : Surveille l'espace disque consommé par Docker : occupation du
#               système de fichiers de la racine Docker, espace récupérable
#               (images orphelines, cache de build, volumes sans conteneur) et
#               journaux de conteneurs sans rotation qui grossissent sans fin
# Date        : 2026-10-18
# Version     : 1.0
# Usage       : ./check_docker_espace.sh -m <disque|recuperable|journaux>
#               [-E <regex_exclusion>] [-w <warn>] [-c <crit>] [-l <libelle>]
#               [-t <timeout>] [-h]
# Codes retour: 0=OK 1=WARNING 2=CRITICAL 3=UNKNOWN
# =============================================================================

readonly OK=0
readonly WARNING=1
readonly CRITICAL=2
readonly UNKNOWN=3
# awk formaterait les décimales avec une virgule sous une locale française
export LC_ALL=C

mode="disque"
exclusion=""
seuil_warning=""
seuil_critical=""
libelle="Espace Docker"
delai=30

afficher_aide() {
    cat <<AIDE
Usage: $(basename "$0") [options]

  -m  Mode :
        disque      occupation du système de fichiers qui porte la racine
                    Docker (/var/lib/docker), en % (défaut)
        recuperable espace que docker system prune libérerait : images et
                    cache de build inutilisés, volumes sans conteneur, en Go
        journaux    plus gros journal de conteneur, en Mo ; signale les
                    conteneurs en json-file sans max-size (rotation absente)
  -E  Exclure les conteneurs dont le nom correspond à cette regex (journaux)
  -w  Seuil warning (disque : % défaut 80 ; recuperable : Go défaut 10 ;
      journaux : Mo défaut 500)
  -c  Seuil critical (disque : défaut 90 ; recuperable : défaut 30 ;
      journaux : défaut 2000)
  -l  Libellé affiché dans la sortie
  -t  Délai maximum en secondes (défaut 30)

Droits : root (mode journaux : taille des fichiers sous /var/lib/docker),
groupe docker ailleurs ; via sudo depuis NRPE.
AIDE
}

while getopts "m:E:w:c:l:t:h" opt; do
    case $opt in
        m) mode="$OPTARG" ;;
        E) exclusion="$OPTARG" ;;
        w) seuil_warning="$OPTARG" ;;
        c) seuil_critical="$OPTARG" ;;
        l) libelle="$OPTARG" ;;
        t) delai="$OPTARG" ;;
        h) afficher_aide; exit $UNKNOWN ;;
        *) echo "UNKNOWN - Option invalide"; exit $UNKNOWN ;;
    esac
done

command -v docker >/dev/null 2>&1 || { echo "UNKNOWN - docker introuvable"; exit $UNKNOWN; }
racine=$(timeout "$delai" docker info --format '{{.DockerRootDir}}' 2>&1)
code=$?
[[ $code -eq 124 ]] && { echo "CRITICAL - ${libelle} : démon Docker sans réponse en ${delai}s"; exit $CRITICAL; }
if [[ $code -ne 0 || "$racine" != /* ]]; then
    erreur=$(echo "$racine" | grep -v '^$' | head -1 | cut -c1-100)
    echo "UNKNOWN - ${libelle} : démon Docker inaccessible (${erreur:-socket illisible : groupe docker ou sudo})"; exit $UNKNOWN
fi

# Convertit une taille affichée par docker (582.9MB, 1.29GB, 0B) en octets
octets() {
    awk -v t="$1" 'BEGIN {
        if (match(t, /^[0-9.]+/)) { n = substr(t, 1, RLENGTH); u = substr(t, RLENGTH + 1) } else { print 0; exit }
        f["B"] = 1; f["kB"] = 1e3; f["KB"] = 1e3; f["MB"] = 1e6; f["GB"] = 1e9; f["TB"] = 1e12
        printf "%.0f", n * (u in f ? f[u] : 1) }'
}

# Compare une valeur aux seuils (alerte quand elle MONTE)
conclure() {
    local valeur="$1" detail="$2" perfdata="$3"
    if awk -v v="$valeur" -v s="$seuil_critical" 'BEGIN{ exit !(v >= s) }'; then
        echo "CRITICAL - ${libelle} : ${detail} | ${perfdata}"; exit $CRITICAL
    elif awk -v v="$valeur" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
        echo "WARNING - ${libelle} : ${detail} | ${perfdata}"; exit $WARNING
    fi
    echo "OK - ${libelle} : ${detail} | ${perfdata}"
    exit $OK
}

case "$mode" in
    disque)
        [[ -z "$seuil_warning"  ]] && seuil_warning=80
        [[ -z "$seuil_critical" ]] && seuil_critical=90
        ligne=$(df -P "$racine" 2>/dev/null | awk 'NR == 2 { print $2, $3, $4, $6 }')
        [[ -z "$ligne" ]] && { echo "UNKNOWN - ${libelle} : df impossible sur ${racine}"; exit $UNKNOWN; }
        read -r taille utilise libre point <<< "$ligne"
        taux=$(awk -v u="$utilise" -v l="$libre" 'BEGIN{ printf "%.1f", u * 100 / (u + l) }')
        libre_go=$(awk -v l="$libre" 'BEGIN{ printf "%.1f", l / 1048576 }')
        perfdata="'occupation'=${taux}%;${seuil_warning};${seuil_critical};0;100 'libre'=$(( libre * 1024 ))B;;;0"
        conclure "$taux" "${point} (racine Docker ${racine}) occupé à ${taux}%, ${libre_go} Go libres" "$perfdata"
        ;;

    recuperable)
        [[ -z "$seuil_warning"  ]] && seuil_warning=10
        [[ -z "$seuil_critical" ]] && seuil_critical=30
        lignes=$(timeout "$delai" docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null)
        [[ -z "$lignes" ]] && { echo "UNKNOWN - ${libelle} : docker system df sans réponse"; exit $UNKNOWN; }
        total=0; detail=""; perfdata=""
        while IFS='|' read -r type recuperable; do
            [[ -z "$type" ]] && continue
            valeur=$(octets "${recuperable%% *}")
            total=$(( total + valeur ))
            nom=$(echo "$type" | tr 'A-Z ' 'a-z_')
            perfdata+="'${nom}'=${valeur}B;;;0 "
            [[ "$valeur" -gt 0 ]] && detail+="${type} ${recuperable%% *}, "
        done <<< "$lignes"
        go=$(awk -v o="$total" 'BEGIN{ printf "%.1f", o / 1e9 }')
        perfdata="'recuperable'=${go}GB;${seuil_warning};${seuil_critical};0 ${perfdata% }"
        conclure "$go" "${go} Go récupérables${detail:+ (${detail%, })}" "$perfdata"
        ;;

    journaux)
        [[ -z "$seuil_warning"  ]] && seuil_warning=500
        [[ -z "$seuil_critical" ]] && seuil_critical=2000
        # Rotation réglée par le démon (daemon.json) : vaut pour tout conteneur sans log-opt
        max_demon=""
        [[ -r /etc/docker/daemon.json ]] && max_demon=$(grep -o '"max-size"[^,}]*' /etc/docker/daemon.json 2>/dev/null)

        lignes=$(timeout "$delai" docker ps -aq 2>/dev/null | xargs -r docker inspect \
                 --format '{{.Name}}|{{.HostConfig.LogConfig.Type}}|{{index .HostConfig.LogConfig.Config "max-size"}}|{{.LogPath}}' 2>/dev/null)
        [[ -z "$lignes" ]] && { echo "OK - ${libelle} : aucun conteneur | 'journal_max'=0MB;${seuil_warning};${seuil_critical};0"; exit $OK; }

        sans_rotation=""; plus_gros=0; nom_gros=""; illisibles=0; total=0
        while IFS='|' read -r nom pilote max chemin; do
            nom="${nom#/}"
            [[ -z "$nom" ]] && continue
            [[ -n "$exclusion" && "$nom" =~ $exclusion ]] && continue
            total=$((total + 1))
            if [[ "$pilote" == "json-file" && ( -z "$max" || "$max" == "<no value>" ) && -z "$max_demon" ]]; then
                sans_rotation+="${nom} "
            fi
            [[ -z "$chemin" || "$pilote" != "json-file" ]] && continue
            if [[ -r "$chemin" ]]; then
                taille=$(stat -c %s "$chemin" 2>/dev/null || echo 0)
                [[ "$taille" -gt "$plus_gros" ]] && { plus_gros="$taille"; nom_gros="$nom"; }
            elif [[ -e "$chemin" || ! -r "$(dirname "$chemin")" ]]; then
                illisibles=$((illisibles + 1))
            fi
        done <<< "$lignes"
        [[ "$illisibles" -gt 0 && -z "$nom_gros" ]] && { echo "UNKNOWN - ${libelle} : journaux illisibles (droits root nécessaires)"; exit $UNKNOWN; }

        mo=$(awk -v o="$plus_gros" 'BEGIN{ printf "%.1f", o / 1048576 }')
        nb_sans_rotation=$(echo "$sans_rotation" | wc -w)
        perfdata="'journal_max'=${mo}MB;${seuil_warning};${seuil_critical};0 'sans_rotation'=${nb_sans_rotation};;;0"
        detail="plus gros journal ${nom_gros:-aucun} : ${mo} Mo"
        # Sans rotation, le journal finit par remplir le disque : signalé même petit
        if [[ "$nb_sans_rotation" -gt 0 ]] && ! awk -v v="$mo" -v s="$seuil_warning" 'BEGIN{ exit !(v >= s) }'; then
            echo "WARNING - ${libelle} : ${detail} / ${nb_sans_rotation}/${total} conteneur(s) sans rotation (log-opt max-size) : $(echo "$sans_rotation" | cut -c1-100)| ${perfdata}"
            exit $WARNING
        fi
        [[ "$nb_sans_rotation" -gt 0 ]] && detail+=" / sans rotation : $(echo "$sans_rotation" | cut -c1-100)"
        conclure "$mo" "$detail" "$perfdata"
        ;;

    *)
        echo "UNKNOWN - Mode inconnu : ${mode} (disque, recuperable, journaux)"
        exit $UNKNOWN
        ;;
esac
