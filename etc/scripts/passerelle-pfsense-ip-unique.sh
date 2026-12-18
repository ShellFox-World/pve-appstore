#!/usr/bin/env bash
# appstore.name: Passerelle pare-feu (IP unique)
# appstore.description: Pour un serveur avec une seule IP publique : Proxmox garde SSH et l'interface web (22, 8006), tout le reste est redirigé vers un pare-feu (OPNsense ou pfSense), qui donne Internet à un ou plusieurs LAN. Crée le bridge de transit, les bridges / VLAN des LAN, les règles NAT, le DHCP du WAN, puis la VM pare-feu déjà configurée (OPNsense).
# appstore.category: Network & Firewall, Mes scripts
# appstore.type: host
# appstore.logo: https://cdn.jsdelivr.net/gh/selfhst/icons@main/webp/pfsense.webp
# appstore.note: Un retour arrière automatique est programmé avant tout changement : sans confirmation de ta part (taper « garder » dans la console), l'ancienne configuration réseau revient toute seule.
# appstore.field: GW_ACTION | Action | select:install=Installer ou modifier,status=Afficher l'état,confirm=Confirmer (annuler le retour arrière),remove=Désinstaller | install
# appstore.field: GW_LANS | Réseaux LAN derrière le pare-feu | lans | lan:192.168.10.0/24
# appstore.field: GW_TRANSIT | Réseau de transit hôte ↔ pare-feu | text | 10.99.0.0/30 | /30 suffit : 1re IP = hôte, 2e IP = WAN du pare-feu
# appstore.field: GW_KEEP_TCP | Ports TCP gardés par Proxmox | text | 22,8006 | tout le reste du TCP part vers le pare-feu
# appstore.field: GW_KEEP_UDP | Ports UDP gardés par Proxmox | text | | vide = tout l'UDP vers le pare-feu (en cluster, corosync 5405-5412 est gardé d'office)
# appstore.field: GW_UPLINK | Interface publique | text | auto | auto = interface de la route par défaut
# appstore.field: GW_PUBIP | IP publique partagée | text | auto | auto = première IPv4 de l'interface publique
# appstore.field: GW_ROLLBACK | Retour arrière auto (minutes) | number | 5
# appstore.field: GW_FIREWALL | Pare-feu à créer ensuite | select:opnsense=OPNsense (configuré automatiquement),pfsense=pfSense (installation manuelle),none=Aucun (VM déjà en place) | opnsense | une carte réseau par bridge LAN (les VLAN passent par une seule carte en trunk)
# appstore.field: GW_FW_PASSWORD | Mot de passe root d'OPNsense | password | | vide = « opnsense » (à changer ensuite)
#
# Schéma :
#   Internet ─► <uplink> (IP publique) ─┬─ ports gardés (22, 8006) ─► Proxmox
#                                        └─ tout le reste (DNAT) ─► <bridge WAN> ─► WAN du pare-feu
#   LAN du pare-feu ─► un bridge par LAN, ou un VLAN sur un bridge « trunk » commun
#
# Format des LAN (GW_LANS) : nom:réseau[:vlan] séparés par « ; »
#   ex. lan:192.168.10.0/24;dmz:192.168.20.0/24;iot:192.168.30.0/24:30
# shellcheck disable=SC1090  # la configuration est lue depuis $CONF
set -euo pipefail
export LC_ALL=C.UTF-8 LANG=C.UTF-8

CONF=/etc/pve-appstore/gateway.conf
STATE=/var/lib/pve-appstore/gw
HELPER=/usr/local/sbin/pve-appstore-gw
UNIT=/etc/systemd/system/pve-appstore-gw.service
SYSCTL=/etc/sysctl.d/99-pve-appstore-gw.conf
PFS_SCRIPT=/etc/pve-appstore/scripts/pfsense-vm.sh
OPN_SCRIPT=/etc/pve-appstore/scripts/opnsense-vm.sh
DHCP_UNIT=/etc/systemd/system/pve-appstore-gw-dhcp.service
NODE=$(hostname)

Y=$'\e[33m'; G=$'\e[32m'; R=$'\e[31m'; B=$'\e[1m'; N=$'\e[0m'
info() { echo "${Y}» $*${N}"; }
ok()   { echo "${G}✔ $*${N}"; }
die()  { echo "${R}✖ $*${N}" >&2; exit 1; }

command -v pvesh >/dev/null || die "à lancer sur un hôte Proxmox VE"
command -v nft >/dev/null || die "nftables est requis"
FORM=${APPSTORE_FORM:-0}        # 1 = valeurs venues du formulaire de l'App Store
INTERACTIVE=0
[ -t 0 ] && command -v whiptail >/dev/null && INTERACTIVE=1
ASK=$INTERACTIVE; [ "$FORM" = 1 ] && ASK=0   # pas de questions quand le formulaire a déjà répondu
BT="pve-appstore · Passerelle pare-feu"

ask() { # ask <var> <question> <défaut> ; « auto » ou vide = défaut
  local __v=$1 q=$2 d=$3 cur=${!1:-}
  [ "$cur" = auto ] && cur=""
  if [ -z "$cur" ]; then
    if [ $ASK -eq 1 ]; then
      cur=$(whiptail --backtitle "$BT" --inputbox "$q" 12 76 "$d" 3>&1 1>&2 2>&3) || die "annulé"
    else
      cur=$d
    fi
  fi
  printf -v "$__v" '%s' "$cur"
}
choose() { # choose <var> <question> <défaut> <tag> <libellé> ...
  local __v=$1 q=$2 d=$3; shift 3
  local cur=${!__v:-}
  if [ -z "$cur" ]; then
    if [ $ASK -eq 1 ] && [ $# -gt 2 ]; then
      cur=$(whiptail --backtitle "$BT" --default-item "$d" --menu "$q" 18 76 8 "$@" 3>&1 1>&2 2>&3) || die "annulé"
    else
      cur=$d
    fi
  fi
  printf -v "$__v" '%s' "$cur"
}
yesno() { # yesno <question> <défaut yes|no>
  if [ $ASK -eq 1 ]; then
    local d=(); [ "$2" = no ] && d=(--defaultno)
    whiptail --backtitle "$BT" "${d[@]}" --yesno "$1" 18 78
  else
    [ "$2" = yes ]
  fi
}

# ------------------------------------------------------------ outil système
write_helper() {
  install -d -m 0755 "$STATE"
  cat > "$HELPER" <<'HELPER_EOF'
#!/bin/bash
# pve-appstore-gw : règles NAT et DHCP de la passerelle pare-feu (IP unique). Créé par pve-appstore.
set -u
CONF=/etc/pve-appstore/gateway.conf
TABLE=pve_appstore_gw
set_of() { echo "$1" | sed 's/,/, /g'; }
case "${1:-}" in
  apply)
    [ -f "$CONF" ] || { echo "pas de $CONF"; exit 1; }
    . "$CONF"
    sysctl -q -w net.ipv4.ip_forward=1
    tcp_rule="iifname \"$GW_UPLINK\" ip daddr $GW_PUBIP tcp dport != { $(set_of "$GW_KEEP_TCP") } dnat to $GW_PF_WAN_IP"
    if [ -n "${GW_KEEP_UDP:-}" ]; then
      udp_rule="iifname \"$GW_UPLINK\" ip daddr $GW_PUBIP udp dport != { $(set_of "$GW_KEEP_UDP") } dnat to $GW_PF_WAN_IP"
    else
      udp_rule="iifname \"$GW_UPLINK\" ip daddr $GW_PUBIP meta l4proto udp dnat to $GW_PF_WAN_IP"
    fi
    nft -f - <<EOF
table ip $TABLE
delete table ip $TABLE
table ip $TABLE {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    $tcp_rule
    $udp_rule
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    oifname "$GW_UPLINK" ip saddr $GW_TRANSIT masquerade
  }
  chain forward {
    type filter hook forward priority filter; policy accept;
    # anti-usurpation : une IP privée venant d'Internet ne passe jamais vers le pare-feu
    iifname "$GW_UPLINK" ip saddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
  }
}
EOF
    ;;
  dhcp)
    # DHCP du WAN du pare-feu : une seule adresse, bail court, rien gardé entre deux démarrages
    . "$CONF"
    p=${GW_TRANSIT#*/}; m=$(( 0xffffffff ^ ((1 << (32 - p)) - 1) ))
    mask="$(( m >> 24 & 255 )).$(( m >> 16 & 255 )).$(( m >> 8 & 255 )).$(( m & 255 ))"
    rm -f /run/pve-appstore-gw-dhcp.leases
    exec /usr/sbin/dnsmasq --keep-in-foreground --conf-file=/dev/null --port=0 \
      --interface="$GW_WAN_BR" --bind-dynamic --except-interface=lo \
      --dhcp-leasefile=/run/pve-appstore-gw-dhcp.leases \
      --dhcp-range="$GW_PF_WAN_IP,$GW_PF_WAN_IP,$mask,2m" \
      --dhcp-option=3,"$GW_HOST_IP" --dhcp-option=6,1.1.1.1,9.9.9.9 \
      --dhcp-authoritative --log-dhcp
    ;;
  flush)
    nft delete table ip $TABLE 2>/dev/null || true
    ;;
  status)
    [ -f "$CONF" ] && { echo "== $CONF"; cat "$CONF"; }
    echo "== règles"; nft list table ip $TABLE 2>/dev/null || echo "(aucune règle chargée)"
    echo "== retour arrière en attente"; systemctl is-active pve-appstore-gw-rollback.timer 2>/dev/null || true
    ;;
  confirm)
    if systemctl stop pve-appstore-gw-rollback.timer 2>/dev/null; then
      echo "retour arrière annulé : configuration conservée"
    else
      echo "aucun retour arrière en attente"
    fi
    ;;
  rollback)
    BK=${2:?fichier de sauvegarde}
    echo "pve-appstore-gw : retour arrière vers $BK"
    systemctl disable --now pve-appstore-gw.service 2>/dev/null || true
    nft delete table ip $TABLE 2>/dev/null || true
    rm -f /etc/network/interfaces.new
    cp -a "$BK" /etc/network/interfaces
    ifreload -a
    if [ -f "$BK.conf" ]; then
      # il y avait déjà une passerelle : on la remet telle quelle
      cp -a "$BK.conf" "$CONF"
      echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-pve-appstore-gw.conf
      systemctl enable --now pve-appstore-gw.service 2>/dev/null || true
      systemctl restart pve-appstore-gw.service 2>/dev/null || true
      systemctl restart pve-appstore-gw-dhcp.service 2>/dev/null || true
      echo "ancienne passerelle restaurée"
    else
      rm -f /etc/sysctl.d/99-pve-appstore-gw.conf
      systemctl disable --now pve-appstore-gw-dhcp.service 2>/dev/null || true
      mv -f "$CONF" "$CONF.rolledback" 2>/dev/null || true
    fi
    ;;
  *) echo "usage : $0 apply|flush|dhcp|status|confirm|rollback <sauvegarde>"; exit 2 ;;
esac
HELPER_EOF
  chmod 0755 "$HELPER"
  cat > "$UNIT" <<'UNIT_EOF'
[Unit]
Description=pve-appstore : règles NAT de la passerelle pare-feu (IP unique)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/pve-appstore-gw apply
ExecStop=/usr/local/sbin/pve-appstore-gw flush

[Install]
WantedBy=multi-user.target
UNIT_EOF
  cat > "$DHCP_UNIT" <<'UNIT_EOF'
[Unit]
Description=pve-appstore : DHCP du WAN du pare-feu (une seule adresse, sur le bridge de transit)
After=network-online.target pve-appstore-gw.service
Wants=network-online.target

[Service]
ExecStart=/usr/local/sbin/pve-appstore-gw dhcp
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT_EOF
  command -v dnsmasq >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dnsmasq-base >/dev/null
  systemctl daemon-reload
}

TAKEN=" "   # bridges déjà réservés pendant ce lancement
FREE=" "    # bridges de l'ancienne passerelle, réutilisables quand on la remplace
bridge_exists() { [[ "$FREE" == *" $1 "* && "$TAKEN" != *" $1 "* ]] && return 1; [[ "$TAKEN" == *" $1 "* ]] || pvesh get "/nodes/$NODE/network/$1" >/dev/null 2>&1 || ip link show "$1" >/dev/null 2>&1; }
alloc_bridge() { # réserve le premier vmbrN libre dans BR (pas de sous-shell : TAKEN doit être mis à jour)
  local i=0; while bridge_exists "vmbr$i"; do i=$((i+1)); done
  BR="vmbr$i"; TAKEN+="$BR "
}
apply_network() { pvesh set "/nodes/$NODE/network" >/dev/null; }

# Bridges gérés par la passerelle (nouveau format GW_LAN_BRIDGES, ancien GW_LAN_BR)
gw_bridges() { echo "$GW_WAN_BR ${GW_LAN_BRIDGES:-${GW_LAN_BR:-}}" | tr ',' ' '; }

# ---------------------------------------------------------------- actions
do_status() { if [ -x "$HELPER" ]; then "$HELPER" status; else echo "La passerelle n'est pas installée."; fi; }

do_remove() {
  [ -f "$CONF" ] || die "aucune passerelle installée (pas de $CONF)"
  . "$CONF"
  local brs used pat
  brs=$(gw_bridges)
  pat=$(echo "$brs" | xargs | tr ' ' '|')
  used=$(grep -lE "bridge=($pat)([,[:space:]]|$)" /etc/pve/qemu-server/*.conf /etc/pve/lxc/*.conf 2>/dev/null | xargs -r -n1 basename | sed 's/\.conf$//' | paste -sd' ' || true)
  [ -n "$used" ] && echo "${Y}! Ces VM/CT utilisent encore ces bridges ($brs) : $used${N}"
  yesno "Retirer la passerelle ?\n\nRègles NAT, service et bridges : $brs${used:+\n\nAttention : utilisés par $used.}" yes || die "annulé"
  [ -f /etc/network/interfaces.new ] && die "des changements réseau sont en attente dans l'interface Proxmox : applique-les ou annule-les d'abord"
  systemctl disable --now pve-appstore-gw.service 2>/dev/null || true
  "$HELPER" flush
  for br in $brs; do
    pvesh delete "/nodes/$NODE/network/$br" >/dev/null 2>&1 && ok "bridge $br retiré" || true
  done
  apply_network
  systemctl disable --now pve-appstore-gw-dhcp.service 2>/dev/null || true
  rm -f "$SYSCTL" "$UNIT" "$DHCP_UNIT"; systemctl daemon-reload
  sysctl -q -w net.ipv4.ip_forward=0
  mv -f "$CONF" "$CONF.removed"
  ok "Passerelle retirée (ancienne configuration dans $CONF.removed)"
}

do_install() {
  local REPLACE=0 OLD_BRS="" OLD_WAN=""
  if [ -f "$CONF" ]; then
    OLD_BRS=$(. "$CONF"; gw_bridges | xargs)
    OLD_WAN=$(. "$CONF"; echo "$GW_WAN_BR")
    yesno "Une passerelle est déjà installée (bridges $OLD_BRS).\n\nLa remplacer par la nouvelle configuration ?\nLes VM/CT branchées perdent le réseau quelques secondes." yes || die "annulé"
    REPLACE=1; FREE=" $OLD_BRS "
    info "passerelle existante : elle sera remplacée (bridges actuels : $OLD_BRS)"
  fi
  [ -f /etc/network/interfaces.new ] && die "des changements réseau sont en attente dans l'interface Proxmox : applique-les ou annule-les d'abord"

  local def_up def_ip
  def_up=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$def_up" ] || die "aucune route par défaut : impossible de deviner l'interface publique"
  ask GW_UPLINK "Interface qui porte l'IP publique" "$def_up"
  def_ip=$(ip -4 -o addr show dev "$GW_UPLINK" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
  [ -n "$def_ip" ] || die "aucune IPv4 sur $GW_UPLINK"
  ask GW_PUBIP "IP publique à partager" "$def_ip"
  grep -q " $GW_PUBIP/" <<<"$(ip -4 -o addr show dev "$GW_UPLINK")" || die "$GW_PUBIP n'est pas sur $GW_UPLINK"

  ask GW_TRANSIT "Réseau de transit (hôte = 1re IP, WAN du pare-feu = 2e IP)" "10.99.0.0/30"
  ask GW_LANS "Réseaux LAN : nom:réseau[:vlan] séparés par « ; »
ex. lan:192.168.10.0/24;dmz:192.168.20.0/24;iot:192.168.30.0/24:30
(sans VLAN = bridge dédié, avec VLAN = tag sur un bridge commun)" "lan:192.168.10.0/24"

  # Validation et calcul des adresses (python : ipaddress)
  local plan
  plan=$(python3 - "$GW_TRANSIT" "$GW_LANS" "$(ip -4 -o addr show | awk -v x="$OLD_WAN" '$2!=x{print $4}' | paste -sd,)" <<'PY'
import ipaddress, re, sys
host_nets = [ipaddress.ip_interface(x).network for x in sys.argv[3].split(",") if x]
def fail(msg):
    print("ERR " + msg); sys.exit(0)
try:
    t = ipaddress.ip_network(sys.argv[1], strict=True)
except ValueError:
    fail(f"réseau de transit invalide : {sys.argv[1]}")
if t.version != 4 or t.num_addresses < 4:
    fail("le transit doit être un réseau IPv4 de /30 ou plus")
entries = [e.strip() for e in re.split(r"[;\n]+", sys.argv[2]) if e.strip()]
if not entries:
    fail("au moins un LAN est nécessaire")
nets, names, vlans = [t], set(), set()
out = []
for e in entries:
    p = e.split(":")
    if len(p) not in (2, 3):
        fail(f"LAN mal écrit : {e} (nom:réseau[:vlan])")
    name, cidr = p[0], p[1]
    vlan = p[2] if len(p) == 3 and p[2] not in ("", "-") else "-"
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,14}", name):
        fail(f"nom de LAN invalide : {name}")
    if name in names:
        fail(f"nom de LAN en double : {name}")
    names.add(name)
    try:
        n = ipaddress.ip_network(cidr, strict=True)
    except ValueError:
        fail(f"réseau invalide pour {name} : {cidr}")
    if n.version != 4 or n.num_addresses < 4:
        fail(f"{name} : réseau IPv4 de /30 ou plus attendu")
    if vlan != "-":
        if not vlan.isdigit() or not 1 <= int(vlan) <= 4094:
            fail(f"VLAN invalide pour {name} : {vlan}")
        if vlan in vlans:
            fail(f"VLAN en double : {vlan}")
        vlans.add(vlan)
    for o in nets:
        if n.overlaps(o):
            fail(f"{name} ({n}) chevauche {o}")
    for o in host_nets:
        if n.overlaps(o) or t.overlaps(o):
            fail(f"{name} ou le transit chevauche un réseau déjà présent sur l'hôte ({o})")
    nets.append(n)
    out.append(f"{name}:{n}:{vlan}:{next(n.hosts())}:{n.prefixlen}")
h = list(t.hosts())
print(f"OK {h[0]} {h[1]} {t.prefixlen} " + ";".join(out))
PY
)
  [[ "$plan" == OK* ]] || die "${plan#ERR }"
  read -r _ GW_HOST_IP GW_PF_WAN_IP GW_TRANSIT_PREFIX LANPLAN <<<"$plan"

  # Ports gardés par l'hôte
  ask GW_KEEP_TCP "Ports TCP gardés par Proxmox (le reste part vers le pare-feu)" "22,8006"
  if [ -z "${GW_KEEP_UDP+x}" ]; then
    GW_KEEP_UDP=""
    [ $ASK -eq 1 ] && GW_KEEP_UDP=$(whiptail --backtitle "$BT" --inputbox "Ports UDP gardés par Proxmox (vide = tout l'UDP vers le pare-feu)" 10 74 "" 3>&1 1>&2 2>&3 || die "annulé")
  fi
  if [ -f /etc/pve/corosync.conf ] && [[ ",$GW_KEEP_UDP," != *",5405-5412,"* ]]; then
    GW_KEEP_UDP=${GW_KEEP_UDP:+$GW_KEEP_UDP,}5405-5412
    echo "${Y}! cluster détecté : UDP 5405-5412 (corosync) gardé par l'hôte${N}"
  fi
  local portre='^[0-9]{1,5}(-[0-9]{1,5})?(,[0-9]{1,5}(-[0-9]{1,5})?)*$'
  [[ "$GW_KEEP_TCP" =~ $portre ]] || die "liste de ports TCP invalide : $GW_KEEP_TCP"
  [ -z "$GW_KEEP_UDP" ] || [[ "$GW_KEEP_UDP" =~ $portre ]] || die "liste de ports UDP invalide : $GW_KEEP_UDP"
  [[ ",$GW_KEEP_TCP," == *",22,"* ]] || echo "${Y}! 22 n'est pas gardé : SSH partira vers le pare-feu${N}"
  [[ ",$GW_KEEP_TCP," == *",8006,"* ]] || echo "${Y}! 8006 n'est pas gardé : l'interface Proxmox partira vers le pare-feu${N}"
  ask GW_ROLLBACK "Retour arrière automatique dans combien de minutes sans confirmation ?" "5"
  [[ "$GW_ROLLBACK" =~ ^[1-9][0-9]?$ ]] || die "durée de retour arrière invalide"

  # Attribution des bridges : WAN, un bridge par LAN sans VLAN, un trunk pour les VLAN
  if [ -n "${GW_WAN_BR:-}" ]; then
    [[ "$GW_WAN_BR" =~ ^vmbr[0-9]{1,4}$ ]] || die "nom de bridge WAN invalide : $GW_WAN_BR"
    bridge_exists "$GW_WAN_BR" && die "$GW_WAN_BR existe déjà"
    TAKEN+="$GW_WAN_BR "
  else
    alloc_bridge; GW_WAN_BR=$BR
  fi
  local lanmap="" lanbridges="" trunk="" name cidr vlan pfip prefix br
  local -a summary_lans=() trunk_vlans=()
  IFS=';' read -r -a LANS <<<"$LANPLAN"
  for l in "${LANS[@]}"; do
    IFS=':' read -r name cidr vlan pfip prefix <<<"$l"
    if [ "$vlan" = "-" ]; then
      alloc_bridge; br=$BR
      lanbridges+="${lanbridges:+,}$br"
    else
      if [ -z "$trunk" ]; then alloc_bridge; trunk=$BR; fi
      br=$trunk
      trunk_vlans+=("$name=$vlan")
    fi
    lanmap+="${lanmap:+;}$name:$cidr:$vlan:$br:$pfip"
    summary_lans+=("$(printf '%-10s %-18s %-9s %s, pare-feu %s' "$name" "$cidr" "$br" "$([ "$vlan" = - ] && echo 'bridge dédié' || echo "VLAN $vlan")" "$pfip")")
  done
  [ -n "$trunk" ] && lanbridges+="${lanbridges:+,}$trunk"
  GW_LAN_BRIDGES=$lanbridges
  GW_TRUNK_BR=$trunk

  local summary
  summary="IP publique : $GW_PUBIP sur $GW_UPLINK
Gardés par Proxmox : TCP $GW_KEEP_TCP${GW_KEEP_UDP:+, UDP $GW_KEEP_UDP}
Tout le reste ─► pare-feu, WAN $GW_PF_WAN_IP via $GW_WAN_BR (hôte $GW_HOST_IP/$GW_TRANSIT_PREFIX)

LAN :
$(printf '  %s\n' "${summary_lans[@]}")
Retour arrière automatique dans $GW_ROLLBACK min sans confirmation.$([ $REPLACE -eq 1 ] && printf '\nRemplace la passerelle actuelle (%s).' "$OLD_BRS")"
  echo; echo "${B}Résumé${N}"; echo "$summary"; echo
  yesno "$summary\n\nAppliquer ?" yes || die "annulé"

  # 1) sauvegarde + retour arrière programmé AVANT tout changement
  write_helper
  local bk
  bk="$STATE/interfaces.$(date +%Y%m%d-%H%M%S)"
  cp -a /etc/network/interfaces "$bk"
  systemctl stop pve-appstore-gw-rollback.timer 2>/dev/null || true
  systemctl reset-failed pve-appstore-gw-rollback.service 2>/dev/null || true
  [ $REPLACE -eq 1 ] && cp -a "$CONF" "$bk.conf"
  systemd-run --quiet --unit=pve-appstore-gw-rollback --on-active="${GW_ROLLBACK}min" "$HELPER" rollback "$bk"
  ok "sauvegarde $bk, retour arrière programmé dans $GW_ROLLBACK min"

  if [ $REPLACE -eq 1 ]; then
    info "Démontage de l'ancienne passerelle"
    systemctl stop pve-appstore-gw.service 2>/dev/null || true
    "$HELPER" flush
    for br in $OLD_BRS; do pvesh delete "/nodes/$NODE/network/$br" >/dev/null 2>&1 || true; done
    apply_network
    ok "ancienne passerelle démontée (elle revient avec le retour arrière si besoin)"
  fi

  # 2) configuration
  cat > "$CONF" <<EOF
# pve-appstore : passerelle pare-feu (IP unique) — générée le $(date '+%d/%m/%Y %H:%M')
GW_UPLINK=$GW_UPLINK
GW_PUBIP=$GW_PUBIP
GW_WAN_BR=$GW_WAN_BR
GW_TRANSIT=$GW_TRANSIT
GW_HOST_IP=$GW_HOST_IP
GW_PF_WAN_IP=$GW_PF_WAN_IP
GW_KEEP_TCP=$GW_KEEP_TCP
GW_KEEP_UDP=$GW_KEEP_UDP
# LAN : nom:réseau:vlan(-=aucun):bridge:ip_du_pare-feu
GW_LANS="$lanmap"
GW_LAN_BRIDGES=$GW_LAN_BRIDGES
GW_TRUNK_BR=$GW_TRUNK_BR
EOF
  chmod 0644 "$CONF"

  # 3) bridges via l'API Proxmox (visibles dans Système > Réseau)
  info "Création des bridges"
  pvesh create "/nodes/$NODE/network" --iface "$GW_WAN_BR" --type bridge --autostart 1 \
    --cidr "$GW_HOST_IP/$GW_TRANSIT_PREFIX" --comments "pve-appstore : transit vers le WAN du pare-feu ($GW_PF_WAN_IP)" >/dev/null
  for l in "${LANS[@]}"; do
    IFS=':' read -r name cidr vlan pfip prefix <<<"$l"
    [ "$vlan" = "-" ] || continue
    br=$(echo "$lanmap" | tr ';' '\n' | awk -F: -v n="$name" '$1==n{print $4}')
    pvesh create "/nodes/$NODE/network" --iface "$br" --type bridge --autostart 1 \
      --comments "pve-appstore : LAN $name ($cidr)" >/dev/null
  done
  if [ -n "$GW_TRUNK_BR" ]; then
    pvesh create "/nodes/$NODE/network" --iface "$GW_TRUNK_BR" --type bridge --autostart 1 --bridge_vlan_aware 1 \
      --comments "pve-appstore : trunk VLAN ($(IFS=,; echo "${trunk_vlans[*]}"))" >/dev/null
  fi
  apply_network
  ok "bridges actifs : $GW_WAN_BR (transit), $(echo "$GW_LAN_BRIDGES" | sed 's/,/, /g')"

  # 4) routage + NAT
  echo "net.ipv4.ip_forward = 1" > "$SYSCTL"
  systemctl enable pve-appstore-gw.service >/dev/null 2>&1
  systemctl restart pve-appstore-gw.service
  ok "règles NAT chargées (table nftables ip pve_appstore_gw)"
  systemctl enable pve-appstore-gw-dhcp.service >/dev/null 2>&1
  systemctl restart pve-appstore-gw-dhcp.service
  ok "DHCP du WAN actif sur $GW_WAN_BR (le pare-feu reçoit $GW_PF_WAN_IP)"

  # 5) vérifications
  local fail=0
  grep -q " $GW_PUBIP/" <<<"$(ip -4 -o addr show dev "$GW_UPLINK")" && ok "$GW_PUBIP toujours sur $GW_UPLINK" || { echo "${R}✖ IP publique absente${N}"; fail=1; }
  grep -q . <<<"$(ip -4 route show default)" && ok "route par défaut présente" || { echo "${R}✖ plus de route par défaut${N}"; fail=1; }
  curl -fsS -m 8 -o /dev/null https://deb.debian.org/ && ok "l'hôte accède toujours à Internet" || { echo "${R}✖ l'hôte n'accède plus à Internet${N}"; fail=1; }
  grep -q " $GW_HOST_IP/" <<<"$(ip -4 -o addr show dev "$GW_WAN_BR")" && ok "$GW_WAN_BR : $GW_HOST_IP" || { echo "${R}✖ $GW_WAN_BR sans adresse${N}"; fail=1; }
  if [ $fail -ne 0 ]; then
    echo "${R}Problème détecté : retour arrière immédiat.${N}"
    systemctl stop pve-appstore-gw-rollback.timer 2>/dev/null || true
    "$HELPER" rollback "$bk"; exit 1
  fi

  # 6) confirmation humaine (même depuis le formulaire : c'est le garde-fou)
  if [ $INTERACTIVE -eq 1 ]; then
    echo
    echo "${B}Vérifie maintenant dans un AUTRE onglet que SSH et https://$GW_PUBIP:8006 répondent.${N}"
    local ans=""
    read -r -t $((GW_ROLLBACK*60 - 30)) -p "Tape « garder » puis Entrée pour conserver la configuration : " ans || true
    if [ "$ans" = "garder" ]; then
      "$HELPER" confirm >/dev/null; ok "configuration conservée"
    else
      echo "${Y}Pas de confirmation : retour arrière dans quelques instants.${N}"; exit 1
    fi
  else
    echo "${Y}Mode non interactif : lance « $HELPER confirm » dans les $GW_ROLLBACK min pour garder la configuration.${N}"
  fi

  # 7) VM pare-feu : WAN sur le transit, une carte par bridge LAN
  local fw=${GW_FIREWALL:-}
  [ -z "$fw" ] && [ "${GW_CREATE_PFSENSE:-}" = no ] && fw=none        # ancien paramètre
  [ -z "$fw" ] && [ "${GW_CREATE_PFSENSE:-}" = yes ] && fw=pfsense
  choose fw "Pare-feu à créer maintenant (WAN sur $GW_WAN_BR, LAN sur $GW_LAN_BRIDGES)" opnsense \
    opnsense "OPNsense, configuré automatiquement" pfsense "pfSense, installation manuelle" none "aucun"
  case "$fw" in
    opnsense)
      if [ -x "$OPN_SCRIPT" ]; then
        OPN_SOURCE=gateway OPN_PASSWORD=${GW_FW_PASSWORD:-} bash "$OPN_SCRIPT" || echo "${R}La création de la VM OPNsense a échoué : la passerelle, elle, est en place.${N}"
      else
        echo "${Y}! $OPN_SCRIPT introuvable : crée la VM OPNsense depuis l'App Store${N}"
      fi
      ;;
    pfsense)
      if [ -x "$PFS_SCRIPT" ]; then
        PFS_WAN=$GW_WAN_BR PFS_LAN_BRIDGES=$GW_LAN_BRIDGES bash "$PFS_SCRIPT" || echo "${R}La création de la VM pfSense a échoué : la passerelle, elle, est en place.${N}"
      else
        echo "${Y}! $PFS_SCRIPT introuvable : crée la VM pfSense depuis l'App Store${N}"
      fi
      ;;
  esac

  # 8) correspondance cartes ↔ LAN (OPNsense est déjà configuré : il l'affiche lui-même)
  if [ "$fw" != opnsense ]; then
    echo
    echo "${B}Réglages à faire dans le pare-feu${N}"
    echo "  vtnet0 = WAN : DHCP (l'hôte lui donne $GW_PF_WAN_IP, passerelle $GW_HOST_IP)"
    local idx=1
    IFS=',' read -r -a NICBR <<<"$GW_LAN_BRIDGES"
    for b in "${NICBR[@]}"; do
      if [ "$b" = "$GW_TRUNK_BR" ]; then
        echo "  vtnet$idx = trunk ($b) : crée les VLAN (parent vtnet$idx) :"
        for l in "${LANS[@]}"; do
          IFS=':' read -r name cidr vlan pfip prefix <<<"$l"
          [ "$vlan" = "-" ] || echo "      VLAN $vlan → interface « $name » : $pfip/$prefix"
        done
      else
        for l in "${LANS[@]}"; do
          IFS=':' read -r name cidr vlan pfip prefix <<<"$l"
          [ "$vlan" = "-" ] || continue
          [ "$(echo "$lanmap" | tr ';' '\n' | awk -F: -v n="$name" '$1==n{print $4}')" = "$b" ] && \
            echo "  vtnet$idx = « $name » ($b) : $pfip/$prefix, serveur DHCP activé"
        done
      fi
      idx=$((idx+1))
    done
    cat <<EOF
  Les IP privées venant d'Internet sont déjà bloquées par l'hôte : seule la passerelle
  $GW_HOST_IP arrive en IP privée sur le WAN.
  Ouvre ensuite tes services dans Firewall > NAT > Port Forward (80/443 vers ton reverse proxy…).
  Les VM/CT d'un LAN : carte sur son bridge (et le tag VLAN pour les LAN en VLAN).
EOF
  fi
  cat <<EOF

${B}Commandes utiles${N}
  $HELPER status     état des règles
  Relancer ce script depuis l'App Store : état, confirmation, désinstallation.
EOF
}

# ---------------------------------------------------------------- menu
if [ -z "${GW_ACTION:-}" ]; then
  if [ -f "$CONF" ]; then
    choose GW_ACTION "La passerelle est déjà installée" "status" \
      "status" "Afficher l'état" "install" "Modifier (remplacer la configuration)" "confirm" "Confirmer (annule le retour arrière en attente)" "remove" "Désinstaller"
  else
    GW_ACTION=install
  fi
fi
echo "${B}Passerelle pare-feu (IP unique)${N}"
case "$GW_ACTION" in
  install) do_install ;;
  status)  do_status ;;
  confirm) if [ -x "$HELPER" ]; then "$HELPER" confirm; else echo "rien à confirmer"; fi ;;
  remove)  do_remove ;;
  *) die "action inconnue : $GW_ACTION" ;;
esac
