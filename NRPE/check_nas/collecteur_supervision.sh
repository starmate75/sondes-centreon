#!/bin/bash
# =============================================================================
# Développé avec amour par Romain Joire
# https://www.linkedin.com/in/romain-joire/
# -----------------------------------------------------------------------------
# Nom         : collecteur_supervision.sh
# Description : Point d'entrée unique et en lecture seule, côté NAS Synology,
#               pour les sondes qui l'interrogent par SSH : conteneurs, tâches
#               planifiées, cluster, VPN, échecs de connexion, serveur PXE.
#               Appelé par une clé SSH verrouillée : seuls les mots-clés listés
#               ici sont exécutables, toute autre commande est refusée
# Date        : 2026-12-23
# Version     : 1.0
# Usage       : ssh <nas> <vpn|cluster|pare-feu|crons|conteneurs|
#                          echecs-connexion|pxe-images|pxe-sante|
#                          pxe-securite|pxe-stats>
# =============================================================================
# Les sondes restent sur le poller, sans agent ni compte à droits étendus sur le
# NAS : la clé de Centreon ne sait que poser une question de la liste. Chaque
# réponse est faite de lignes simples, l'évaluation revient à la sonde.
#
# QUI UTILISE QUOI
#
#   vpn               lu par check_vpn_transmission.sh
#   cluster           lu par check_cluster_synology.sh
#   pare-feu          lu par check_cluster_synology.sh
#   crons             lu par check_crons_nas.sh
#   conteneurs        lu par check_conteneurs_nas.sh
#   echecs-connexion  lu par check_synology_echecs_connexion.sh
#   pxe-images        lu par check_pxe_images.sh
#   pxe-sante         lu par check_pxe_sante.sh
#   pxe-securite      lu par check_pxe_securite.sh
#   pxe-stats         lu par check_pxe_statistiques.sh
#
# MISE EN PLACE
#
#   Adapter les constantes en tête de script, retirer les questions inutiles,
#   puis déposer le collecteur sur le NAS :
#   ssh <compte>@<nas> 'cat > /volume1/docker/_scripts/collecteur_supervision.sh && chmod 755 /volume1/docker/_scripts/collecteur_supervision.sh' < collecteur_supervision.sh
#
#   Le compte lance certaines lectures par sudo, sans mot de passe. Sur le NAS,
#   ligne à mettre dans /etc/sudoers.d/collecteur :
#   <compte> ALL=(root) NOPASSWD: /usr/local/bin/docker, /sbin/iptables, /usr/bin/sqlite3, /bin/netstat, /bin/grep, /usr/bin/test, /usr/bin/cmp, /usr/syno/sbin/synoshare, /usr/syno/bin/synoacltool
#
#   Clé de l'utilisateur du moteur, sur le poller :
#   sudo -u centreon-engine ssh-keygen -t ed25519
#
#   Clé publique à inscrire sur une seule ligne, sur le NAS, dans le fichier
#   authorized_keys du compte :
#   command="/volume1/docker/_scripts/collecteur_supervision.sh",no-agent-forwarding,no-port-forwarding,no-pty,no-user-rc,no-X11-forwarding ssh-ed25519 AAAA... centreon-engine@centreon
#
#   Vérification depuis le poller, la seconde commande devant être refusée :
#   sudo -u centreon-engine ssh <compte>@<nas> conteneurs
#   sudo -u centreon-engine ssh <compte>@<nas> id
# =============================================================================
readonly DOCKER="/usr/local/bin/docker"
readonly IP_CLUSTER_DISTANTE="10.32.72.244"
readonly JOURNAUX="/volume1/docker/_logs"
# Tâches planifiées suivies : préfixe de leur journal, <tâche>_<date>.log
readonly TACHES="maj_images_docker_nas rechercher_saisons_manquantes_nas sauvegarde_docker_nas pxe/maj_images"
readonly PXE_RACINE="/volume1/pxe"
readonly PXE_DEPOT="/volume1/sauvegarde/git/scripts/pxe"
readonly PXE_CATALOGUE="${PXE_DEPOT}/catalogue.conf"
readonly PXE_CONTENEURS="pxe-dnsmasq pxe-http"

case "${SSH_ORIGINAL_COMMAND:-}" in
    vpn)
        echo "sante=$(sudo ${DOCKER} inspect gluetun --format '{{.State.Health.Status}}' 2>/dev/null)"
        echo "ip_tunnel=$(sudo ${DOCKER} exec gluetun wget -qO- -T 8 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\r\n')"
        echo "transmission=$(sudo ${DOCKER} inspect transmission --format '{{.State.Health.Status}}' 2>/dev/null)"
        ;;
    cluster)
        for port in 2380 2385 5001 16509 3264 5566; do
            if timeout 3 bash -c "echo > /dev/tcp/${IP_CLUSTER_DISTANTE}/${port}" 2>/dev/null; then
                echo "${port}=ok"
            else
                echo "${port}=ko"
            fi
        done
        ;;
    pare-feu)
        sudo /sbin/iptables -S INPUT_FIREWALL 2>/dev/null
        ;;
    crons)
        # Journal le plus recent de chaque tache planifiee : horodatage, puis
        # nombre de lignes ERREUR qu'il contient. Sans ce second champ, une
        # tache lancee a l'heure mais echouee restait invisible : le script de
        # mise a jour des images a echoue 9 nuits sur 11 sans alerte.
        for tache in ${TACHES}; do
            recent=$(/usr/bin/stat -c '%Y %n' "${JOURNAUX}/${tache}"_*.log 2>/dev/null | sort -rn | head -1)
            if [ -n "${recent}" ]; then
                erreurs=$(/bin/grep -c '\[ERREUR\]' "${recent#* }" 2>/dev/null)
                [ -z "${erreurs}" ] && erreurs=0
                echo "${tache}=${recent%% *}|${erreurs}"
            else
                echo "${tache}=absent"
            fi
        done
        ;;
    conteneurs)
        # Nom, etat et sante de chaque conteneur ; "-" si pas de test de sante
        sudo ${DOCKER} ps -a --format '{{.Names}}={{.State}}' 2>/dev/null
        ;;
    echecs-connexion)
        # Echecs de connexion DSM (web, SSH, FTP...) des 30 derniers jours :
        # horodatage|utilisateur|ip|protocole. Filtrage par fenetre cote sonde.
        sudo /usr/bin/sqlite3 -separator '|' "/var/log/synolog/.SYNOCONNDB" \
            "SELECT time, COALESCE(username,''), COALESCE(ip,''), COALESCE(protocol,'') FROM logs WHERE (msg LIKE '%failed to log in%' OR msg LIKE '%failed to sign in%') AND time > strftime('%s','now','-30 days') ORDER BY time DESC" 2>/dev/null
        ;;
    pxe-images)
        # Etat des images du serveur PXE, ecrit par maj_images.sh a chaque passage
        # (horodatage « genere= », puis une ligne « image=famille|code|... » par
        # famille). L'evaluation (a jour, en retard, Windows exclu) est faite cote
        # sonde.
        /bin/cat "${JOURNAUX}/pxe/etat_images.txt" 2>/dev/null
        ;;
    pxe-sante)
        # Serveur PXE : conteneurs, ecoutes reseau, export NFS, regle de pare-feu
        # et coherence entre le catalogue et ce qui est reellement prepare.
        for conteneur in ${PXE_CONTENEURS}; do
            echo "conteneur_${conteneur}=$(sudo ${DOCKER} inspect "${conteneur}" \
                --format '{{.State.Status}}|{{.RestartCount}}' 2>/dev/null)"
        done
        ecoutes=$(sudo /bin/netstat -lnu 2>/dev/null; sudo /bin/netstat -lnt 2>/dev/null)
        for ecoute in udp:67 udp:69 udp:4011 tcp:8069 tcp:2049; do
            echo "ecoute_${ecoute%%:*}_${ecoute#*:}=$(printf '%s\n' "${ecoutes}" \
                | /bin/grep "^${ecoute%%:*}" | /bin/grep -c ":${ecoute#*:}[[:space:]]")"
        done
        echo "export_nfs=$(sudo /bin/grep -c "^${PXE_RACINE}[[:space:]]" /etc/exports 2>/dev/null)"
        # Un DISCOVER DHCP arrive en source 0.0.0.0 : sans cette regle, DSM le
        # rejette et plus aucune machine ne demarre en PXE. Une republication
        # UPnP peut reecrire les regles du pare-feu.
        echo "regle_dhcp=$(sudo /sbin/iptables -S INPUT_FIREWALL 2>/dev/null | /bin/grep -c -- '--dport 67 ')"
        # Entree du catalogue sans manifeste = image absente du menu
        /bin/grep -vE '^[[:space:]]*(#|$)' "${PXE_CATALOGUE}" 2>/dev/null | /usr/bin/cut -d'|' -f1 \
            | while read -r id; do
                [ -f "${PXE_RACINE}/boot/${id}/manifeste" ] || echo "non_preparee=${id}"
            done
        echo "entrees_catalogue=$(/bin/grep -cvE '^[[:space:]]*(#|$)' "${PXE_CATALOGUE}" 2>/dev/null)"
        echo "menu_modifie=$(/usr/bin/stat -c %Y "${PXE_RACINE}/tftp/grub/grub.cfg" 2>/dev/null)"
        echo "cle_signature=$(sudo /usr/bin/test -s /volume1/docker/pxe/secureboot/PXE.key && echo ok || echo absente)"
        echo "occupation_volume=$(/bin/df -P /volume1 2>/dev/null | /bin/awk 'NR == 2 { sub("%", "", $5); print $5 }')"
        # Noyau dont la signature par la cle PXE a echoue (manifeste ecrit par
        # pxe.sh) : l'entree demarre sans Secure Boot, mais pas sur le X1
        /bin/grep -l '^signature=echec' "${PXE_RACINE}"/boot/*/manifeste 2>/dev/null \
            | /bin/sed -e "s|^${PXE_RACINE}/boot/||" -e 's|/manifeste$||' -e 's/^/non_signe=/'
        # Configuration en service differente du depot git (seule source, deployee
        # par pxe.sh -d) : une retouche faite sur le NAS serait ecrasee au prochain
        # deploiement, ou le depot ne decrit plus la realite
        for paire in docker-compose.yml:docker-compose.yml dnsmasq.conf:config/dnsmasq.conf \
            http.conf:config/http.conf outils/Dockerfile:outils/Dockerfile outils/lancer.sh:outils/lancer.sh; do
            sudo /usr/bin/cmp -s "${PXE_DEPOT}/nas/${paire%%:*}" "/volume1/docker/pxe/${paire#*:}" \
                || echo "ecart_config=${paire#*:}"
        done
        # Dernier passage de maj_images.sh : horodatage, lignes ERREUR du journal
        recent=$(/usr/bin/stat -c '%Y %n' "${JOURNAUX}"/pxe/maj_images_*.log 2>/dev/null | sort -rn | head -1)
        if [ -n "${recent}" ]; then
            echo "dernier_passage=${recent%% *}|$(/bin/grep -c '\[ERREUR\]' "${recent#* }" 2>/dev/null)"
        else
            echo "dernier_passage=absent"
        fi
        ;;
    pxe-securite)
        # Compte pxe-lecture : son mot de passe est lisible sur le LAN (script
        # d'installation Windows). Attendu : lecture seule sur « pxe », refus sur
        # tout autre partage. Un partage cree apres coup n'a pas d'ACE pour lui et
        # peut lui etre ouvert par le groupe users : il ressort alors en « aucune ».
        for partage in $(sudo /usr/syno/sbin/synoshare --enum ALL 2>/dev/null | /usr/bin/tail -n +3); do
            chemin=$(sudo /usr/syno/sbin/synoshare --get "${partage}" 2>/dev/null \
                | /bin/sed -n 's/^[[:space:]]*Path \.*\[\(.*\)\]$/\1/p')
            if [ -z "${chemin}" ] || [ ! -d "${chemin}" ]; then
                echo "partage_${partage}=indisponible"
                continue
            fi
            infos=$(sudo /usr/syno/sbin/synoshare --get "${partage}" 2>/dev/null)
            # Partage en mode Linux (sans ACL, ex. surveillance) : droits portes par
            # les listes Deny / RW / RO du partage
            if printf '%s\n' "${infos}" | /bin/grep -q 'ACL \.*\[no\]'; then
                liste=aucune
                for type in Deny RO RW; do
                    printf '%s\n' "${infos}" | /bin/grep -E "^[[:space:]]*${type} list" \
                        | /bin/grep -qE '[[,]pxe-lecture[],]' && { liste="${type}"; break; }
                done
                echo "partage_${partage}=liste:${liste}"
                continue
            fi
            ace=$(sudo /usr/syno/bin/synoacltool -get "${chemin}" 2>/dev/null \
                | /bin/grep -o 'user:pxe-lecture:[a-z]*:[-a-zA-Z]*' | /usr/bin/head -1)
            echo "partage_${partage}=${ace:-aucune}"
        done
        echo "groupes_pxe_lecture=$(/usr/bin/id -Gn pxe-lecture 2>/dev/null)"
        # Cles SSH du PXE dans le compte courant : options de restriction en tete
        # de ligne (tout ce qui precede le type de cle)
        /bin/awk '/pxe-kit-postinstall|pxe-outils/ {
                opts = ""
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^(ssh-|ecdsa-|sk-)/) break
                    opts = opts (opts == "" ? "" : " ") $i
                }
                nom = ($0 ~ /pxe-kit-postinstall/) ? "kit" : "outils"
                print "cle_" nom "=" (opts == "" ? "AUCUNE" : opts)
            }' "${HOME}/.ssh/authorized_keys" 2>/dev/null
        ;;
    pxe-stats)
        # Usage du serveur PXE (metriques, sans alerte) : demarrages des dernieres
        # 24 h (menu GRUB servi en UEFI, iPXE en BIOS) et place occupee
        journal_dnsmasq=$(sudo ${DOCKER} logs --since 24h pxe-dnsmasq 2>&1)
        echo "demarrages_uefi_24h=$(printf '%s\n' "${journal_dnsmasq}" | /bin/grep -c 'sent /srv/tftp/grub/grub.cfg')"
        echo "demarrages_bios_24h=$(printf '%s\n' "${journal_dnsmasq}" | /bin/grep -c 'sent /srv/tftp/undionly.0')"
        echo "requetes_http_24h=$(sudo ${DOCKER} logs --since 24h pxe-http 2>/dev/null | /usr/bin/wc -l)"
        echo "taille_ko=$(/usr/bin/du -sk "${PXE_RACINE}" 2>/dev/null | /usr/bin/cut -f1)"
        echo "images=$(/bin/grep -cvE '^[[:space:]]*(#|$)' "${PXE_CATALOGUE}" 2>/dev/null)"
        ;;
    *)
        echo "REFUSE - commande non autorisee" >&2
        exit 1
        ;;
esac
