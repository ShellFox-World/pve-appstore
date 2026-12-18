#!/usr/bin/env bash
# appstore.name: OPNsense (VM, configurée automatiquement)
# appstore.description: Crée une VM pare-feu OPNsense à partir de l'image officielle déjà installée (aucun installateur). La configuration est générée et chargée au premier démarrage : WAN, LAN, VLAN, DHCP, règles et mot de passe. Avec la passerelle IP unique, reprend ses LAN tels quels.
# appstore.category: Network & Firewall, Mes scripts
# appstore.type: host
# appstore.logo: https://cdn.jsdelivr.net/gh/selfhst/icons@main/webp/opnsense.webp
# appstore.website: https://opnsense.org/
# appstore.documentation: https://docs.opnsense.org/
# appstore.port: 443
# appstore.note: Le premier démarrage prend 3 à 5 minutes : le script charge la configuration par la console série, agrandit le disque puis redémarre la VM. Laisse la console ouverte jusqu'à la fin.
# appstore.field: OPN_SOURCE | Configuration réseau | select:gateway=Reprendre la passerelle IP unique,manual=Bridges choisis ci-dessous | gateway | « passerelle » = WAN sur le transit, LAN / VLAN de la passerelle
# appstore.field: OPN_PASSWORD | Mot de passe root | password | | vide = mot de passe par défaut « opnsense » (à changer ensuite)
# appstore.field: OPN_VMID | ID de la VM | vmid:qemu | auto
# appstore.field: OPN_NAME | Nom de la VM | text | opnsense
# appstore.field: OPN_CORES | vCPU | number | 2
# appstore.field: OPN_RAM | RAM (Mo) | number | 2048 | 2048 minimum conseillé
# appstore.field: OPN_DISK | Disque (Go) | number | 16 | 8 minimum
# appstore.field: OPN_STORAGE | Stockage du disque | storage:images | auto
# appstore.field: OPN_WAN | Bridge WAN (mode manuel) | bridge | auto | WAN en DHCP
# appstore.field: OPN_LAN_BRIDGES | Bridges LAN (mode manuel) | bridges | auto | LAN 192.168.1.1/24, puis 192.168.2.1/24…
# appstore.field: OPN_VERSION | Version | text | auto | auto = dernière version publiée (ex. 26.7)
# appstore.field: OPN_START | Démarrer et configurer la VM | checkbox | yes
#
# Fonctionnement :
#   1. télécharge l'image « nano » officielle (disque OPNsense déjà installé), vérifie sa somme SHA-256 ;
#   2. lit la configuration par défaut de cette version et génère un config.xml (WAN, LAN, VLAN, DHCP, règles) ;
#   3. crée la VM avec cette image comme disque et un petit CD contenant le config.xml ;
#   4. au premier démarrage, répond à l'importeur d'OPNsense par la console série (« cd0 ») ;
#   5. agrandit le système de fichiers à la taille du disque, redémarre, retire le CD.
set -euo pipefail
export LC_ALL=C.UTF-8 LANG=C.UTF-8

MIRROR=${OPN_MIRROR:-https://pkg.opnsense.org/releases}
CACHE=/var/lib/pve-appstore/opnsense
GWCONF=/etc/pve-appstore/gateway.conf
Y=$'\e[33m'; G=$'\e[32m'; R=$'\e[31m'; B=$'\e[1m'; N=$'\e[0m'
info() { echo "${Y}» $*${N}"; }
ok()   { echo "${G}✔ $*${N}"; }
warn() { echo "${Y}! $*${N}"; }
die()  { echo "${R}✖ $*${N}" >&2; exit 1; }

command -v qm >/dev/null || die "à lancer sur un hôte Proxmox VE"
INTERACTIVE=0
[ -t 0 ] && command -v whiptail >/dev/null && INTERACTIVE=1
[ "${APPSTORE_FORM:-0}" = 1 ] && INTERACTIVE=0
BT="pve-appstore · OPNsense"

ask() { # ask <var> <question> <défaut>
  local __v=$1 q=$2 d=$3 cur=${!1:-}
  [ "$cur" = auto ] && cur=""
  [ -n "$cur" ] && { printf -v "$__v" '%s' "$cur"; return; }
  if [ $INTERACTIVE -eq 1 ]; then
    cur=$(whiptail --backtitle "$BT" --inputbox "$q" 10 70 "$d" 3>&1 1>&2 2>&3) || die "annulé"
  else
    cur=$d
  fi
  printf -v "$__v" '%s' "$cur"
}
choose() { # choose <var> <question> <défaut> <tag> <libellé> ...
  local __v=$1 q=$2 d=$3; shift 3
  local cur=${!__v:-}
  [ "$cur" = auto ] && cur=""
  [ -n "$cur" ] && { printf -v "$__v" '%s' "$cur"; return; }
  if [ $INTERACTIVE -eq 1 ] && [ $# -gt 2 ]; then
    cur=$(whiptail --backtitle "$BT" --default-item "$d" --menu "$q" 20 76 10 "$@" 3>&1 1>&2 2>&3) || die "annulé"
  else
    cur=$d
  fi
  printf -v "$__v" '%s' "$cur"
}

WORK=$(mktemp -d); LOOP=""; MNT=""
cleanup() {
  [ -n "$MNT" ] && mountpoint -q "$MNT" && umount "$MNT"
  [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "${B}OPNsense · nouvelle VM${N}"
for t in curl bunzip2 genisoimage python3 perl losetup; do
  command -v "$t" >/dev/null || { info "installation de $t"; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq genisoimage >/dev/null; break; }
done
command -v genisoimage >/dev/null || die "genisoimage manquant (apt install genisoimage)"

# ------------------------------------------------------------ source réseau
choose OPN_SOURCE "Configuration réseau" "$([ -f "$GWCONF" ] && echo gateway || echo manual)" \
  gateway "reprendre la passerelle IP unique ($GWCONF)" manual "choisir les bridges"
LANSPEC=""   # nom:cidr:vlan:bridge:ip;…  (même format que la passerelle)
ADMIN_SRC=""
if [ "$OPN_SOURCE" = gateway ]; then
  [ -f "$GWCONF" ] || die "aucune passerelle installée : lance d'abord « Passerelle pare-feu (IP unique) » ou choisis le mode manuel"
  # shellcheck disable=SC1090
  . "$GWCONF"
  OPN_WAN=$GW_WAN_BR
  OPN_LAN_BRIDGES=${GW_LAN_BRIDGES:-}
  LANSPEC=$GW_LANS
  ADMIN_SRC=$GW_HOST_IP
  WANMODE=gateway
else
  mapfile -t BR < <(ip -br link show type bridge | awk '{print $1}' | grep -v '^fwbr' || true)
  [ ${#BR[@]} -gt 0 ] || die "aucun bridge (vmbr…) sur cet hôte"
  BRM=(); for b in "${BR[@]}"; do BRM+=("$b" "$(ip -br addr show "$b" | awk '{print $3}')"); done
  choose OPN_WAN "Bridge de la carte WAN (DHCP)" "${BR[0]}" "${BRM[@]}"
  grep -qx "$OPN_WAN" <<<"$(printf '%s\n' "${BR[@]}")" || die "bridge WAN introuvable : $OPN_WAN"
  if [ -z "${OPN_LAN_BRIDGES:-}" ] || [ "$OPN_LAN_BRIDGES" = auto ]; then
    OPN_LAN_BRIDGES=""
    for b in "${BR[@]}"; do [ "$b" != "$OPN_WAN" ] && { OPN_LAN_BRIDGES=$b; break; }; done
    [ -n "$OPN_LAN_BRIDGES" ] || die "il faut au moins un second bridge pour le LAN"
  fi
  i=1; IFS=',' read -r -a LB <<<"$OPN_LAN_BRIDGES"
  for b in "${LB[@]}"; do
    grep -qx "$b" <<<"$(printf '%s\n' "${BR[@]}")" || die "bridge LAN introuvable : $b"
    [ "$b" != "$OPN_WAN" ] || die "le bridge WAN ne peut pas servir aussi de LAN"
    n=lan; [ $i -gt 1 ] && n="lan$i"
    LANSPEC+="${LANSPEC:+;}$n:192.168.$i.0/24:-:$b:192.168.$i.1"; i=$((i+1))
  done
  WANMODE=dhcp
fi
[ -n "$OPN_LAN_BRIDGES" ] || die "aucun bridge LAN"

# ---------------------------------------------------------------- ressources
ask OPN_VMID "ID de la VM" "$(pvesh get /cluster/nextid)"
[[ "$OPN_VMID" =~ ^[1-9][0-9]{2,8}$ ]] || die "ID invalide"
qm status "$OPN_VMID" >/dev/null 2>&1 && die "la VM $OPN_VMID existe déjà"
ask OPN_NAME  "Nom de la VM" "opnsense"
[[ "$OPN_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "nom de VM invalide"
ask OPN_CORES "Nombre de vCPU" "2"
ask OPN_RAM   "RAM (Mo)" "2048"
ask OPN_DISK  "Taille du disque (Go)" "16"
[[ "$OPN_CORES$OPN_RAM$OPN_DISK" =~ ^[0-9]+$ ]] || die "valeurs CPU / RAM / disque invalides"
[ "$OPN_DISK" -ge 8 ] || die "8 Go de disque minimum"
mapfile -t ST < <(pvesm status --content images --enabled 1 2>/dev/null | awk 'NR>1{printf "%s\n%s · %.0f Go libres\n",$1,$2,$6/1048576}')
[ ${#ST[@]} -gt 0 ] || die "aucun stockage n'accepte les disques de VM"
choose OPN_STORAGE "Stockage du disque" "${ST[0]}" "${ST[@]}"
mapfile -t IST < <(pvesm status --content iso --enabled 1 | awk 'NR>1{print $1}')
[ ${#IST[@]} -gt 0 ] || die "aucun stockage n'accepte les ISO (pour le CD de configuration)"
ISO_STORAGE=${OPN_ISO_STORAGE:-${IST[0]}}

OPN_PASSWORD=${OPN_PASSWORD:-}
if [ -z "$OPN_PASSWORD" ] && [ $INTERACTIVE -eq 1 ]; then
  OPN_PASSWORD=$(whiptail --backtitle "$BT" --passwordbox "Mot de passe root d'OPNsense (vide = « opnsense »)" 10 70 3>&1 1>&2 2>&3) || die "annulé"
fi
PW=${OPN_PASSWORD:-opnsense}
[ ${#PW} -ge 6 ] || die "mot de passe trop court (6 caractères minimum)"
[[ "$PW" =~ ^[[:print:]]+$ ]] || die "le mot de passe ne doit contenir que des caractères imprimables"

# ------------------------------------------------------------------- image
install -d -m 0700 "$CACHE"
VER=${OPN_VERSION:-auto}
if [ "$VER" = auto ]; then
  VER=$(curl -fsSL "$MIRROR/" | grep -oE 'href="[0-9]+\.[0-9]+/"' | grep -oE '[0-9]+\.[0-9]+' | sort -V | tail -1)
  [ -n "$VER" ] || die "impossible de lire la liste des versions sur $MIRROR"
fi
[[ "$VER" =~ ^[0-9]+\.[0-9]+$ ]] || die "version invalide : $VER"
IMG="OPNsense-$VER-nano-amd64.img"
SUMS="OPNsense-$VER-checksums-amd64.sha256"
info "OPNsense $VER (image nano)"
curl -fsSL -o "$CACHE/$SUMS" "$MIRROR/$VER/$SUMS" || die "sommes de contrôle introuvables pour $VER"
WANT=$(sed -nE "s/^SHA256 \($IMG\.bz2\) = ([0-9a-f]{64})$/\1/p" "$CACHE/$SUMS")
[ -n "$WANT" ] || die "pas d'image nano pour la version $VER"
if [ -f "$CACHE/$IMG.bz2" ] && [ "$(sha256sum "$CACHE/$IMG.bz2" | cut -d' ' -f1)" = "$WANT" ]; then
  ok "image déjà en cache"
else
  info "Téléchargement de $IMG.bz2 (≈ 500 Mo)"
  curl -fL --progress-bar -o "$CACHE/$IMG.bz2.part" "$MIRROR/$VER/$IMG.bz2"
  [ "$(sha256sum "$CACHE/$IMG.bz2.part" | cut -d' ' -f1)" = "$WANT" ] || { rm -f "$CACHE/$IMG.bz2.part"; die "somme SHA-256 incorrecte, image rejetée"; }
  mv "$CACHE/$IMG.bz2.part" "$CACHE/$IMG.bz2"
  ok "somme SHA-256 vérifiée"
fi
info "Décompression"
bunzip2 -c "$CACHE/$IMG.bz2" > "$WORK/disk.img"

# configuration par défaut de cette version (lecture seule)
modprobe ufs 2>/dev/null || true
LOOP=$(losetup -f --show -r "$WORK/disk.img")
MNT="$WORK/mnt"; mkdir -p "$MNT"
mount -t ufs -o ro,ufstype=ufs2 "$LOOP" "$MNT" || die "impossible de lire l'image (module ufs du noyau)"
[ -f "$MNT/usr/local/etc/config.xml" ] || die "config.xml par défaut absent de l'image"
cp "$MNT/usr/local/etc/config.xml" "$WORK/default.xml"
umount "$MNT"; losetup -d "$LOOP"; LOOP=""; MNT=""

# -------------------------------------------------------------- config.xml
# Mot de passe : bcrypt ($2y$, accepté par PHP), sel tiré de /dev/urandom
HASH=$(PW="$PW" perl -e '
  my @a = (".", "/", "A".."Z", "a".."z", "0".."9");
  open my $r, "<", "/dev/urandom" or die; read $r, my $b, 22;
  my $salt = join "", map { $a[ord($_) % 64] } split //, $b;
  print crypt($ENV{PW}, "\$2y\$10\$" . $salt);')
[[ "$HASH" =~ ^\$2y\$10\$.{53}$ ]] || die "impossible de chiffrer le mot de passe"

TZ_HOST=$(timedatectl show -p Timezone --value 2>/dev/null || echo Etc/UTC)
mkdir -p "$WORK/iso/conf"
OUT="$WORK/iso/conf/config.xml" DEF="$WORK/default.xml" LANSPEC="$LANSPEC" LANBRS="$OPN_LAN_BRIDGES" \
WANMODE="$WANMODE" ADMIN_SRC="$ADMIN_SRC" HASH="$HASH" HOST="$OPN_NAME" TZ_HOST="$TZ_HOST" \
python3 - > "$WORK/summary.txt" <<'PY'
import copy, ipaddress, os, xml.etree.ElementTree as ET
E = os.environ
tree = ET.parse(E["DEF"]); root = tree.getroot()

def child(parent, tag, text=None):
    el = parent.find(tag)
    if el is None:
        el = ET.SubElement(parent, tag)
    if text is not None:
        el.text = text
    return el
def drop(parent, tag):
    for el in parent.findall(tag):
        parent.remove(el)

drop(root, "trigger_initial_wizard")              # pas d'assistant : tout est déjà réglé
sysel = root.find("system")
for t in ("use_mfs_tmp", "use_mfs_var"):        # disque persistant (journaux gardés)
    drop(sysel, t)
child(sysel, "hostname", E["HOST"])
child(sysel, "domain", "internal")
child(sysel, "timezone", E["TZ_HOST"])
for u in sysel.findall("user"):
    if u.findtext("name") == "root":
        child(u, "password", E["HASH"])

# cartes : vtnet0 = WAN, puis une carte par bridge LAN (dans l'ordre de la passerelle)
nic = {b: "vtnet%d" % (i + 1) for i, b in enumerate([b for b in E["LANBRS"].split(",") if b])}
lans = []
for item in [x for x in E["LANSPEC"].split(";") if x]:
    name, cidr, vlan, br, ip = item.split(":")
    net = ipaddress.ip_network(cidr, strict=False)
    lans.append(dict(name=name, net=net, vlan=None if vlan in ("", "-") else int(vlan), br=br, ip=ip))

ifs = root.find("interfaces")
wan, lan_tpl = ifs.find("wan"), copy.deepcopy(ifs.find("lan"))
drop(ifs, "lan")
child(wan, "if", "vtnet0")
child(wan, "ipaddr", "dhcp")                   # l'hôte sert 10.99.0.2 en DHCP sur le transit
drop(wan, "ipaddrv6")
if E["WANMODE"] == "gateway":
    # IP privées bloquées par l'hôte (anti-usurpation) : ici, seul l'hôte doit pouvoir administrer
    child(wan, "blockpriv", "0")
    child(wan, "descr", "WAN (transit Proxmox)")

vlans = root.find("vlans")
if vlans is None and any(l["vlan"] for l in lans):
    vlans = ET.SubElement(root, "vlans")
vlan_no = 0
keys = []
for i, l in enumerate(lans):
    key = "lan" if i == 0 else "opt%d" % i
    keys.append(key)
    dev = nic[l["br"]]
    if l["vlan"]:
        vlan_no += 1
        vdev = "vlan0%d" % vlan_no
        v = ET.SubElement(vlans, "vlan")
        for t, val in (("if", dev), ("tag", str(l["vlan"])), ("pcp", "0"), ("proto", None),
                       ("descr", l["name"]), ("vlanif", vdev)):
            ET.SubElement(v, t).text = val
        dev = vdev
    el = copy.deepcopy(lan_tpl); el.tag = key
    child(el, "if", dev)
    child(el, "descr", l["name"])
    child(el, "ipaddr", l["ip"])
    child(el, "subnet", str(l["net"].prefixlen))
    for t in ("ipaddrv6", "subnetv6", "track6-interface", "track6-prefix-id"):
        drop(el, t)
    ifs.append(el)
    l["key"], l["dev"] = key, dev

# DHCP (Dnsmasq) sur chaque LAN : du 100e au 199e hôte, ou toute la plage si le réseau est petit
dm = root.find("dnsmasq")
child(dm, "interface", ",".join(keys))
drop(dm, "dhcp_ranges")
for l in lans:
    hosts = list(l["net"].hosts())
    start, end = (hosts[99], hosts[min(198, len(hosts) - 1)]) if len(hosts) > 120 else (hosts[len(hosts) // 4], hosts[-1])
    if start <= ipaddress.ip_address(l["ip"]) <= end:   # l'IP du pare-feu reste hors de la plage
        start = ipaddress.ip_address(l["ip"]) + 1
    r = ET.SubElement(dm, "dhcp_ranges")
    ET.SubElement(r, "interface").text = l["key"]
    ET.SubElement(r, "start_addr").text = str(start)
    ET.SubElement(r, "end_addr").text = str(end)
    l["dhcp"] = "%s – %s" % (start, end)

# règles : chaque LAN sort partout (IPv4), comme la règle par défaut du LAN
rules = root.find("OPNsense/Firewall/Filter/rules")
tpl = None
for r in list(rules):
    if r.findtext("ipprotocol") == "inet" and r.findtext("interface") == "lan":
        tpl = copy.deepcopy(r)
    rules.remove(r)
seq = 1
def add_rule(iface, src, desc, proto="any", dst="any", port=None):
    global seq
    r = copy.deepcopy(tpl)
    child(r, "sequence", str(seq)); seq += 1
    child(r, "interface", iface); child(r, "protocol", proto)
    child(r, "source_net", src); child(r, "destination_net", dst)
    if port:
        child(r, "destination_port", port)
    child(r, "description", desc)
    rules.append(r)
for l in lans:
    add_rule(l["key"], l["key"], "%s vers tout (pve-appstore)" % l["name"])
if E["ADMIN_SRC"]:
    add_rule("wan", E["ADMIN_SRC"] + "/32", "Administration depuis l'hôte Proxmox (tunnel SSH)",
             proto="TCP", dst="(self)", port="443")

ET.indent(tree, "  ")
tree.write(E["OUT"], encoding="unicode", xml_declaration=True)
for l in lans:
    print("  %-10s %-18s %-8s %-6s %s, DHCP %s" % (l["name"], l["net"], l["dev"], l["br"], l["ip"], l["dhcp"]))
PY
ok "config.xml généré"
echo "  WAN        vtnet0 ($OPN_WAN), DHCP"
cat "$WORK/summary.txt"

ISO_NAME="pve-appstore-opnsense-$OPN_VMID-config.iso"
ISO_DIR=$(pvesm path "$ISO_STORAGE:iso/$ISO_NAME" | xargs dirname)
genisoimage -quiet -o "$ISO_DIR/$ISO_NAME" -J -R -V OPNCONF "$WORK/iso"
chmod 600 "$ISO_DIR/$ISO_NAME"

# ---------------------------------------------------------------- création
info "Création de la VM $OPN_VMID ($OPN_NAME)"
NET=(--net0 "virtio,bridge=$OPN_WAN,firewall=0")
i=1; IFS=',' read -r -a LB <<<"$OPN_LAN_BRIDGES"
for b in "${LB[@]}"; do NET+=("--net$i" "virtio,bridge=$b,firewall=0"); i=$((i+1)); done
qm create "$OPN_VMID" --name "$OPN_NAME" --ostype other --machine q35 --cpu host \
  --cores "$OPN_CORES" --memory "$OPN_RAM" --balloon 0 --scsihw virtio-scsi-single \
  --serial0 socket --ide2 "$ISO_STORAGE:iso/$ISO_NAME,media=cdrom" "${NET[@]}" \
  --onboot 1 --tags "opnsense;firewall;appstore" \
  --description "OPNsense $VER créé par pve-appstore le $(date '+%d/%m/%Y %H:%M').
WAN : net0 ($OPN_WAN) · LAN : $OPN_LAN_BRIDGES." >/dev/null
DISK=$(qm disk import "$OPN_VMID" "$WORK/disk.img" "$OPN_STORAGE" --format raw 2>&1 | sed -nE "s/.*unused0:([^ ']+).*/\1/p" | tail -1)
[ -n "$DISK" ] || DISK=$(qm config "$OPN_VMID" | sed -nE 's/^unused0: (.*)$/\1/p')
[ -n "$DISK" ] || die "import du disque échoué"
qm set "$OPN_VMID" --scsi0 "$DISK,discard=on,iothread=1" --boot order=scsi0 >/dev/null
qm resize "$OPN_VMID" scsi0 "${OPN_DISK}G" >/dev/null
rm -f "$WORK/disk.img"
ok "VM $OPN_VMID créée (disque ${OPN_DISK} Go)"

ask OPN_START "Démarrer et configurer la VM maintenant ? (yes/no)" "yes"
if [ "$OPN_START" != yes ]; then
  warn "VM non démarrée. Au premier démarrage, dans la console série : appuie sur une touche à « Press any key to start the configuration importer », puis tape cd0."
  exit 0
fi

# --------------------------------------------------- premier démarrage (série)
info "Premier démarrage : chargement de la configuration (3 à 5 min)"
# DHCP du transit remis à zéro : l'adresse du WAN ne doit pas rester réservée à une ancienne VM
[ "$WANMODE" = gateway ] && systemctl restart pve-appstore-gw-dhcp.service 2>/dev/null || true
qm start "$OPN_VMID"
LOG=/var/log/pve-appstore/opnsense-$OPN_VMID-console.log
mkdir -p /var/log/pve-appstore
SOCK=/var/run/qemu-server/$OPN_VMID.serial0 PW="$PW" LOG="$LOG" python3 - <<'PY'
import os, re, socket, sys, time
sock_path, pw, log = os.environ["SOCK"], os.environ["PW"], open(os.environ["LOG"], "ab")
for _ in range(50):
    try:
        s = socket.socket(socket.AF_UNIX); s.connect(sock_path); break
    except OSError:
        time.sleep(0.2)
else:
    sys.exit("console série inaccessible")
s.settimeout(1)
buf = b""
def expect(pat, timeout, fail=None):
    global buf
    end = time.time() + timeout
    while time.time() < end:
        m = re.search(pat, buf)
        if m:
            buf = buf[m.end():]
            return True
        if fail and re.search(fail, buf):
            sys.exit("échec : " + re.search(fail, buf).group(0).decode(errors="replace"))
        try:
            d = s.recv(4096)
        except socket.timeout:
            continue
        if not d:
            sys.exit("console série fermée")
        log.write(d); log.flush(); buf += d
    sys.exit("délai dépassé en attendant : " + pat.decode())
def send(t):
    time.sleep(0.3); s.sendall(t.encode())
def step(msg):
    print("\x1b[32m✔ %s\x1b[0m" % msg, flush=True)

expect(rb"Press any key to start the configuration importer", 300); send(" ")
expect(rb"Select device to import from", 60); send("cd0\r")
expect(rb"Starting import for partition", 30)
step("importeur lancé sur le CD de configuration")
expect(rb"login: ", 900, fail=rb"could not be (found|mounted|decrypted)|No known partition layout")
step("OPNsense a démarré avec la configuration générée")
# agrandissement du disque : marqueur growfs puis redémarrage
send("root\r"); expect(rb"Password:", 30); send(pw + "\r")
expect(rb"Enter an option:", 60, fail=rb"Login incorrect"); send("8\r")
expect(rb"# $|#\s*$|\$ $", 30)
send("touch /.probe.for.growfs && reboot\r")
expect(rb"login: ", 900)
step("disque agrandi, OPNsense redémarré")
PY
qm set "$OPN_VMID" --ide2 none,media=cdrom >/dev/null
rm -f "$ISO_DIR/$ISO_NAME"
ok "CD de configuration retiré et supprimé"

if [ "$WANMODE" = gateway ]; then
  WANIP=$GW_PF_WAN_IP
  for _ in $(seq 1 30); do
    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://$WANIP/" || true)
    [ "$code" = 200 ] || [ "$code" = 302 ] && break; sleep 4
  done
  [ "${code:-000}" = 200 ] || [ "${code:-000}" = 302 ] && ok "interface web joignable depuis l'hôte (https://$WANIP)" || warn "interface web pas encore joignable depuis l'hôte (code ${code:-000})"
fi

PUB=${GW_PUBIP:-"<IP de l'hôte>"}
cat <<EOF

${B}OPNsense est prêt${N}
  Identifiant : root · mot de passe : $([ -n "$OPN_PASSWORD" ] && echo "celui du formulaire" || echo "opnsense (change-le : System > Access > Users)")
EOF
if [ "$WANMODE" = gateway ]; then cat <<EOF
  Interface web, par un tunnel SSH vers Proxmox (jamais exposée sur Internet) :
      ssh -L 8443:$GW_PF_WAN_IP:443 root@$PUB
      puis https://localhost:8443
  Les VM / CT d'un LAN : carte réseau sur son bridge (avec le tag VLAN pour un LAN en VLAN),
  IP en DHCP. Pour publier un service : Firewall > NAT > Port Forward sur l'interface WAN.
EOF
else cat <<EOF
  Interface web : https://<IP LAN> depuis une machine du LAN (ex. https://192.168.1.1).
EOF
fi
echo "  Journal de la console série : $LOG"

# carnet des installations (Notes de la VM + « Mes installations » dans l'App Store)
if [ "$WANMODE" = gateway ]; then
  REC_URL="https://localhost:8443"; REC_NOTE="Tunnel : ssh -L 8443:$GW_PF_WAN_IP:443 root@$PUB"
else
  REC_URL="https://${LANSPEC#*:*:*:*:}"; REC_URL="${REC_URL%%;*}"; REC_NOTE="Depuis une machine du LAN"
fi
REC_CRED="root / $([ -n "$OPN_PASSWORD" ] && echo "$OPN_PASSWORD" || echo "opnsense (par défaut, à changer)")"
if [ -n "${APPSTORE_RESULT:-}" ] && [ -w "$APPSTORE_RESULT" ]; then
  printf 'vmid=%s\nurl=%s\ncred=%s\nnote=%s\n' "$OPN_VMID" "$REC_URL" "$REC_CRED" "$REC_NOTE" >> "$APPSTORE_RESULT"
elif [ -x /usr/local/sbin/pve-appstore-run ]; then
  /usr/local/sbin/pve-appstore-run record "$OPN_VMID" "app=OPNsense $VER" "url=$REC_URL" "cred=$REC_CRED" "note=$REC_NOTE" >/dev/null || true
fi
