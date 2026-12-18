#!/bin/bash
# pve-appstore : (ré)applique les patchs sur pve-manager. Idempotent.
# Appelé par install.sh et par le hook apt après chaque mise à jour de paquets.
set -u
NODES=/usr/share/perl5/PVE/API2/Nodes.pm
TPL=/usr/share/pve-manager/index.html.tpl
JS_SRC=/usr/local/share/pve-appstore/pve-appstore.js
JS_DST=/usr/share/pve-manager/js/pve-appstore.js
QUIET=0; [ "${1:-}" = "--from-apt" ] && QUIET=1
say() { [ $QUIET -eq 1 ] || echo "$@"; }

changed_api=0; changed_ui=0

# 1) Commande « appstore » dans la console xterm (termproxy)
if [ -f "$NODES" ] && ! grep -q "# pve-appstore" "$NODES"; then
  cp -a "$NODES" /var/lib/pve-appstore/Nodes.pm.orig
  perl -0pi -e '
    s/(my \$shell_cmd_map = \{\n)/$1    \x27appstore\x27 => { # pve-appstore\n        cmd => [\x27\/usr\/local\/sbin\/pve-appstore-run\x27], # pve-appstore\n        allowed_re => qr\/^[A-Za-z0-9_.:=\\\/\\\@+,-]{1,256}\$\/, # pve-appstore\n    }, # pve-appstore\n/;
    s/(\n)([ \t]*)(if \(defined\(\$args\) && defined\(\$def->\{allowed_args\}\)\) \{)/$1$2if (defined(\$args) && defined(\$def->{allowed_re})) { # pve-appstore\n$2    for my \$a (split("\\0", \$args)) { # pve-appstore\n$2        raise_param_exc({ \x27cmd-opts\x27 => "invalid cmd parameter" }) if \$a !~ \$def->{allowed_re}; # pve-appstore\n$2        push \@\$cmd, \$a; # pve-appstore\n$2    } # pve-appstore\n$2} # pve-appstore\n$2$3/;
  ' "$NODES"
  if [ "$(grep -c '# pve-appstore' "$NODES")" -ne 10 ] || ! perl -I/usr/share/perl5 -c "$NODES" >/dev/null 2>&1; then
    echo "pve-appstore: patch API impossible sur cette version de pve-manager, fichier restauré" >&2
    cp -a /var/lib/pve-appstore/Nodes.pm.orig "$NODES"
  else
    changed_api=1; say "✔ API : commande appstore ajoutée"
  fi
fi

# 2) Script de l'onglet dans l'interface
if [ -f "$JS_SRC" ] && ! cmp -s "$JS_SRC" "$JS_DST"; then
  install -m 0644 "$JS_SRC" "$JS_DST"; changed_ui=1; say "✔ UI : pve-appstore.js installé"
fi
if [ -f "$TPL" ] && ! grep -q "pve-appstore.js" "$TPL"; then
  sed -i '/pvemanagerlib\.js/a\    <script type="text/javascript" src="/pve2/js/pve-appstore.js?ver=[% version %]-[% manager_mtime %]-APPSTORE_VER"></script>' "$TPL"
  changed_ui=1; say "✔ UI : chargement ajouté à index.html.tpl"
fi
# version (anti-cache navigateur) = date du script installé
if [ -f "$JS_DST" ]; then
  v=$(stat -c %Y "$JS_DST")
  sed -i -E "s/(pve-appstore\.js\?ver=[^\"]*-)(APPSTORE_VER|[0-9]+)\"/\1$v\"/" "$TPL"
fi

if [ $changed_api -eq 1 ]; then systemctl restart pvedaemon; fi
if [ $changed_api -eq 1 ] || [ $changed_ui -eq 1 ]; then systemctl restart pveproxy; fi
exit 0
