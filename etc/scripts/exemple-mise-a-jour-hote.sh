#!/usr/bin/env bash
# appstore.name: Mise à jour de l'hôte (exemple)
# appstore.description: Exemple de script local : met à jour les paquets de l'hôte Proxmox et nettoie le cache apt.
# appstore.category: Mes scripts
# appstore.type: host
# appstore.logo: https://cdn.jsdelivr.net/gh/selfhst/icons@main/webp/proxmox.webp
#
# En-têtes reconnus : name (obligatoire), description, category (séparées par des virgules),
# type (host | lxc), logo, website, documentation, port, note, quick (yes/no), cpu, ram, disk.
# Avec quick: yes, le formulaire d'installation rapide passe ses valeurs en variables
# d'environnement : var_hostname, var_ctid, var_cpu, var_ram, var_disk, var_brg, var_net,
# var_gateway, var_vlan, var_container_storage, var_template_storage, var_unprivileged, var_pw
# (et les mêmes en APPSTORE_HOSTNAME, APPSTORE_CTID, …).
set -euo pipefail

echo "» apt update"
apt-get update
echo "» apt dist-upgrade"
DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade
apt-get -y autoremove
apt-get clean
echo "Fait."
