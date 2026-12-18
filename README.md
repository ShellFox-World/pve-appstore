# App Store pour Proxmox VE

[![CI](https://github.com/ShellFox-World/pve-appstore/actions/workflows/ci.yml/badge.svg)](https://github.com/ShellFox-World/pve-appstore/actions/workflows/ci.yml)
[![Licence GPL-3.0](https://img.shields.io/badge/licence-GPL--3.0-orange)](LICENSE)

Un onglet **App Store** dans l'interface de chaque nœud Proxmox VE : le catalogue
[community-scripts](https://community-scripts.github.io/ProxmoxVE/) (plus de 770 applis) et tes propres scripts bash,
installables en formulaire ou en terminal, sans quitter l'interface. Un projet [ShellFox](https://shellfox.fr).

Testé sur Proxmox VE 9.3.

## Installation

En root sur le nœud :

```bash
curl -fsSL https://github.com/ShellFox-World/pve-appstore/releases/latest/download/pve-appstore.tar.gz | tar xz
bash pve-appstore/install.sh
```

Puis Ctrl+F5 dans l'interface web → *Nœud* → **App Store**.

Désinstallation (la configuration et les journaux sont conservés) :

```bash
bash /usr/local/lib/pve-appstore/uninstall.sh
```

## Fonctions

- **Catalogue** : synchronisé chaque nuit vers 4 h 20 depuis l'API publique de community-scripts, ou à la demande avec le bouton « Synchroniser ».
- **Installation rapide** (LXC) : formulaire (ID, nom, CPU, RAM, disque, stockage, bridge, VLAN, IP fixe ou DHCP), puis installation sans question.
- **Installation en terminal** : le script tourne dans la console xterm de Proxmox, comme en SSH.
- **Carnet des accès** : l'URL et les identifiants générés sont écrits dans les notes de la VM ou du conteneur, et consultables avec la commande `appstore` dans la console du nœud.
- **Mes installations** : historique, état, accès direct à la VM ou au conteneur.
- **Modèles maison** fournis : VM OPNsense, VM pfSense, passerelle « une seule IP publique », mise à jour de l'hôte.

## Tes scripts

Dépose des `.sh` dans `/etc/pve-appstore/scripts/`, ou liste des dépôts Git dans `/etc/pve-appstore/repos.list` :

```text
# Une ligne par dépôt : URL [branche]
https://github.com/moncompte/mes-scripts-proxmox.git main
```

Seuls les scripts qui ont l'en-tête `# appstore.name: …` sont publiés. En-têtes optionnels :
`description`, `category`, `type` (host|lxc), `logo`, `website`, `documentation`, `port`, `note`, `quick`, `cpu`, `ram`, `disk`
et `field` (champs du formulaire). Voir `etc/scripts/exemple-mise-a-jour-hote.sh`.

## Fonctionnement

- `lib/sync.py` construit le catalogue (`/var/lib/pve-appstore/catalog.json`).
- `bin/pve-appstore-run` lance les installations via la console termproxy de Proxmox (réservé à `root@pam`).
- `lib/apply-patches.sh` ajoute l'onglet à l'interface et une route à l'API du nœud. Un hook APT le relance après chaque mise à jour de `pve-manager`.
- Journaux : `/var/log/pve-appstore/`.

> ⚠️ L'addon modifie des fichiers de `pve-manager`. Il est réversible (désinstallation propre), mais teste-le d'abord sur un nœud hors production.

## Licence

[GPL-3.0](LICENSE) © ShellFox. Les scripts du catalogue appartiennent au projet community-scripts et à leurs auteurs.
