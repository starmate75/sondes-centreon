# Sondes Centreon et Nagios en bash

**Sondes de supervision** écrites à la main par **Romain Joire**, expert Centreon certifié (Centreon Lead Expert) et expert Linux depuis 2009.

Chaque sonde a sa fiche détaillée (raison d'être, options, exemples, intégration Centreon) sur **[www.supervision.joire.fr](https://www.supervision.joire.fr/)**.

## Principes

- **Bash uniquement** (PowerShell pour les rares sondes qui s'exécutent sur un hôte Windows) : une bibliothèque homogène, qui se relit et se corrige avec le même outillage.
- **Format standard des plugins Nagios** : codes retour OK / WARNING / CRITICAL / UNKNOWN, une ligne de sortie lisible, des données de performance (perfdata) pour la métrologie. Elles tournent sous Centreon comme sous Nagios, Icinga ou Naemon.
- **Peu de dépendances** : `curl`, `jq`, `awk` et les outils de base du système, rien à installer de plus dans la plupart des cas.
- **Chaque sonde est autodocumentée** : en-tête avec description, usage, exemples et commande Centreon prête à l'emploi ; `-h` affiche l'aide.

## Récupérer seulement ce qui vous sert

Inutile de cloner toute la bibliothèque.

Une seule sonde :

```bash
curl -fLO https://raw.githubusercontent.com/starmate75/sondes-centreon/main/NRPE/check_systeme/check_charge_moyenne.sh
chmod +x check_charge_moyenne.sh
./check_charge_moyenne.sh -h
```

Un seul domaine, par exemple les bases de données :

```bash
git clone --filter=blob:none --sparse https://github.com/starmate75/sondes-centreon.git
cd sondes-centreon
git sparse-checkout set NRPE/check_bdd
```

## Organisation

Le premier niveau est le mode d'exécution, le second le domaine supervisé.

| Mode | Exécution |
|---|---|
| `NRPE/` | sur l'hôte supervisé (NRPE, agent Centreon CMA) ou depuis le poller pour les API REST |
| `SNMP/` | depuis le poller, à distance, pour les équipements fermés (switches, imprimantes, baies) |
| `Windows/` | sur un hôte Windows (NSClient++ ou agent CMA) |

| Domaine | Sondes | Contenu |
|---|---:|---|
| `check_administration` — Administration | 7 | Entreprises, TVA, BODACC, marchés publics, rappels de produits et jours fériés. |
| `check_agents` — Pollers et agents | 3 | Pollers en retard, agents NRPE, CMA et SNMP : ce qui collecte doit répondre, et dans la bonne version. |
| `check_alertes` — Alertes | 4 | Tempêtes, alertes oubliées, plages de maintenance sans fin, services instables ou muets. |
| `check_app` — Applicatifs | 55 | Automatisation, exécution, IA locale, impression et licences. |
| `check_bdd` — Bases de données | 53 | PostgreSQL, MariaDB, Oracle, SQL Server, MongoDB, Redis, Elasticsearch, et leurs réplications. |
| `check_cameras` — Caméras | 6 | Reolink, Frigate, ONVIF et Surveillance Station : une caméra qui répond n'enregistre pas forcément. |
| `check_centreon` — Centreon | 19 | La plateforme qui surveille tout, surveillée à son tour : broker, engine, gorgone, base, graphes et licence. |
| `check_cloud` — Multi-cloud | 32 | Une même sonde chez AWS, Azure et GCP : coûts et budget, quotas, buckets publics, ressources orphelines. |
| `check_collaboration` — check_collaboration | 10 |  |
| `check_conteneur` — Registres et versions | 39 | Registres d'images et retard des conteneurs sur leur version amont, tous moteurs. |
| `check_devops` — DevOps | 39 | Les autres outils de l'usine logicielle. |
| `check_domotique` — Philips Hue | 8 | Pont, ampoules, piles, capteurs et automatisations. |
| `check_ecrans` — Écrans et enceintes | 2 | Kodi, Android TV, Google Home et Sonos. |
| `check_energie` — Énergie | 3 | Tempo, prix de gros de l'électricité et intensité carbone du réseau français. |
| `check_energie_maison` — Énergie de la maison | 3 | Compteur Linky, panneaux solaires et borne de recharge. |
| `check_environnement` — Environnement et open data | 30 | Météo-France, Vigicrues, Géorisques, qualité de l'air : l'open data public mis sous surveillance. |
| `check_fichier` — Fichiers | 10 | Âge, présence, nombre, taille, dépôts git. |
| `check_finance` — Finance | 2 | Cours et marché immobilier, sur les données ouvertes. |
| `check_generique` — Sondes génériques | 7 | API REST, Prometheus, motifs de journaux, OID SNMP : une sonde pour tout le reste. |
| `check_home_assistant` — Home Assistant | 3 | Intégrations en échec, entités indisponibles, piles faibles et sauvegardes. |
| `check_kubernetes` — Kubernetes | 66 | Nœuds, API, etcd, certificats, versions, capacité et état interne. |
| `check_kvm` — QEMU/KVM | 36 | Hôte KVM, démons libvirt, domaines, stockage, réseaux, Open vSwitch, QEMU et images qcow2. |
| `check_materiel` — Matériel | 28 | IPMI, Redfish, RAID, mémoire ECC, PCI Express, onduleurs, GPU, Raspberry Pi, imprimantes. |
| `check_mediatheque` — Médiathèque | 7 | Jellyfin, Plex, Sonarr, Radarr, Prowlarr, Bazarr et Seerr, supervisés de bout en bout. |
| `check_messagerie` — Messagerie | 19 | SMTP et IMAP de bout en bout, SPF/DKIM/DMARC, listes noires, Rspamd, Zimbra. |
| `check_modules_connectes` — Zigbee et modules | 4 | Zigbee2MQTT, Shelly, Tasmota et ESPHome : signal, température et micrologiciels. |
| `check_nas` — NAS Synology | 12 | Cluster, conteneurs, tâches planifiées, exposition et tentatives de connexion. |
| `check_observabilite` — Observabilité | 33 | Les autres outils de supervision et de journalisation. |
| `check_paquets` — Paquets et mises à jour | 21 | APT, DNF, Flatpak, Snap, dépôts et signatures, paquets cassés ou modifiés, noyaux. |
| `check_processus` — Processus et services | 13 | Processus, services systemd, cron, zombies. |
| `check_reseau` — Liaisons et interfaces | 81 | Agrégats, VLAN, MTU, optiques, débit, qualité de liaison et pile TCP d'un serveur Linux. |
| `check_saas` — Twilio, Telegram et Tailscale | 37 | SMS, robots et réseau privé : solde, livraison des messages, clés expirées. |
| `check_sauvegarde` — Sauvegardes | 41 | Fraîcheur, taille, rétention, chiffrement, copies, et la seule preuve qui compte : la restauration. |
| `check_scale` — Scale Computing HC3 | 40 | Une gamme complète écrite sur l'API d'un hyperviseur hyperconvergé. |
| `check_securite` — Durcissement et accès | 61 | Bastion SSH, TLS, sudoers, démarrage sécurisé, exposition et vulnérabilités. |
| `check_sewan` — Téléphonie Sewan | 48 | Une supervision complète bâtie sur l'API GraphQL d'un opérateur de téléphonie. |
| `check_stockage` — Disques et baies | 38 | Disques, inodes, SMART, Ceph, multipath, baies NetApp et Pure, projections de saturation. |
| `check_superviseurs` — Autres superviseurs | 6 | Checkmk, LibreNMS, SmokePing, et le guet extérieur qui surveille le superviseur. |
| `check_systeme` — Système | 48 | Le socle Linux : charge, mémoire, PSI, systemd, noyau, plantages, démarrage, journaux. |
| `check_telechargements` — Téléchargements | 3 | Transmission, qBittorrent et SABnzbd : files bloquées et disques pleins. |
| `check_telephonie` — SIP et STUN | 11 | Réponse d'un serveur SIP, et traversée des box par STUN et TURN. |
| `check_transport` — Transports | 8 | Trains, bus GTFS temps réel, routes nationales, prix des carburants. |
| `check_traps` — Traps SNMP | 2 | Le démon qui les reçoit, et ceux que personne n'a encore traduits. |
| `check_virtualisation` — Virtualisation | 36 | Les autres hyperviseurs. |
| `check_web` — Sites web | 26 | Certificats, domaines, URL, plan du site, WebSocket et intégrité. |

## Utilisation

Les sondes qui ont besoin d'identifiants les lisent dans un fichier de configuration à créer sur la machine qui les exécute ; le chemin et le modèle à remplir sont donnés dans leur en-tête et sur leur fiche.

## Note

Le code publié ici est une copie anonymisée de la bibliothèque de production : adresses, noms d'hôtes et comptes ont été remplacés par des valeurs d'exemple.

## Auteur

**Romain Joire** — [www.romain.joire.fr](https://www.romain.joire.fr/) · [LinkedIn](https://www.linkedin.com/in/romain-joire/) · [www.supervision.joire.fr](https://www.supervision.joire.fr/)

## Licence

[MIT](LICENSE) — réutilisation libre, à condition de conserver la mention « Copyright (c) Romain Joire » et le texte de la licence.
