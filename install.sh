#!/bin/bash
# Installe pve-appstore sur un nœud Proxmox VE 8/9. À lancer en root depuis le dossier décompressé.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "à lancer en root"; exit 1; }
command -v pveversion >/dev/null || { echo "ce n'est pas un nœud Proxmox VE"; exit 1; }

echo "» pve-appstore $(cat VERSION) sur $(pveversion)"
command -v git >/dev/null || { echo "» installation de git (dépôts de scripts)"; apt-get install -y -q git >/dev/null; }

install -d -m 0755 /usr/local/lib/pve-appstore /usr/local/share/pve-appstore /var/lib/pve-appstore \
  /var/log/pve-appstore /etc/pve-appstore /etc/pve-appstore/scripts
install -m 0755 lib/sync.py /usr/local/lib/pve-appstore/sync.py
install -m 0644 lib/vault.py /usr/local/lib/pve-appstore/vault.py
install -m 0755 lib/apply-patches.sh /usr/local/lib/pve-appstore/apply-patches.sh
install -m 0755 bin/pve-appstore-run /usr/local/sbin/pve-appstore-run
install -m 0644 share/pve-appstore.js /usr/local/share/pve-appstore/pve-appstore.js
install -m 0755 uninstall.sh /usr/local/lib/pve-appstore/uninstall.sh
cp VERSION /usr/local/share/pve-appstore/VERSION

[ -f /etc/pve-appstore/repos.list ] || install -m 0644 etc/repos.list /etc/pve-appstore/repos.list
# scripts fournis : copiés s'ils n'existent pas encore (tes modifications sont conservées)
for f in etc/scripts/*.sh; do
  [ -e "/etc/pve-appstore/scripts/$(basename "$f")" ] || install -m 0755 "$f" /etc/pve-appstore/scripts/
done

install -m 0644 etc/99pve-appstore /etc/apt/apt.conf.d/99pve-appstore
install -m 0644 systemd/pve-appstore-sync.service systemd/pve-appstore-sync.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now pve-appstore-sync.timer >/dev/null

echo "» patchs pve-manager"
/usr/local/lib/pve-appstore/apply-patches.sh
grep -q "# pve-appstore" /usr/share/perl5/PVE/API2/Nodes.pm || { echo "✖ patch API non appliqué"; exit 1; }

echo "» première synchronisation du catalogue"
/usr/local/lib/pve-appstore/sync.py

echo "✔ Installé. Recharge l'interface web (Ctrl+F5) : onglet « App Store » sur le nœud."
