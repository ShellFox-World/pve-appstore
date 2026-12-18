#!/bin/bash
# Désinstalle pve-appstore et restaure pve-manager. Garde /etc/pve-appstore et les journaux.
set -u
[ "$(id -u)" = 0 ] || { echo "à lancer en root"; exit 1; }
NODES=/usr/share/perl5/PVE/API2/Nodes.pm
TPL=/usr/share/pve-manager/index.html.tpl

systemctl disable --now pve-appstore-sync.timer 2>/dev/null
rm -f /etc/systemd/system/pve-appstore-sync.{service,timer} /etc/apt/apt.conf.d/99pve-appstore
systemctl daemon-reload

sed -i '/# pve-appstore/d' "$NODES"
sed -i '/pve-appstore\.js/d' "$TPL"
rm -f /usr/share/pve-manager/js/pve-appstore.js /usr/share/pve-manager/js/pve-appstore-catalog.json
rm -rf /usr/local/lib/pve-appstore /usr/local/share/pve-appstore /usr/local/sbin/pve-appstore-run /var/lib/pve-appstore
systemctl restart pvedaemon pveproxy
echo "✔ pve-appstore désinstallé (config conservée dans /etc/pve-appstore, journaux dans /var/log/pve-appstore)"
