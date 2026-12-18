#!/usr/bin/env bash
# appstore.name: pfSense CE (VM)
# appstore.description: Crée une VM pare-feu pfSense (FreeBSD) avec une carte WAN et une ou plusieurs cartes LAN. Image au choix : Netgate Installer (dernier snapshot), ISO CE hors ligne, URL perso ou ISO déjà présente.
# appstore.category: Network & Firewall, Mes scripts
# appstore.type: host
# appstore.logo: https://cdn.jsdelivr.net/gh/selfhst/icons@main/webp/pfsense.webp
# appstore.website: https://www.pfsense.org/
# appstore.documentation: https://docs.netgate.com/pfsense/en/latest/recipes/virtualize-proxmox-ve.html
# appstore.port: 443
# appstore.note: Après l'installation dans la console de la VM, retire l'ISO du lecteur et mets pfSense à jour (Système > Mise à jour) pour passer à la dernière 2.8.x.
# appstore.field: PFS_VMID | ID de la VM | vmid:qemu | auto
# appstore.field: PFS_NAME | Nom de la VM | text | pfsense
# appstore.field: PFS_CORES | vCPU | number | 2
# appstore.field: PFS_RAM | RAM (Mo) | number | 2048 | 1024 minimum, 2048 conseillé
# appstore.field: PFS_DISK | Disque (Go) | number | 16
# appstore.field: PFS_STORAGE | Stockage du disque | storage:images | auto
# appstore.field: PFS_WAN | Bridge WAN | bridge | auto | auto = premier bridge de l'hôte
# appstore.field: PFS_LAN_BRIDGES | Bridges LAN | bridges | auto | une carte réseau par bridge, dans l'ordre (vtnet1, vtnet2…) ; auto = le bridge suivant
# appstore.field: PFS_ISO | Image d'installation | select:netgate=Netgate Installer (dernier snapshot),download=pfSense CE hors ligne (2.7.x),url=URL ci-dessous | netgate
# appstore.field: PFS_ISO_URL | URL de l'image (si « URL ») | text | | https://…/image.iso ou .iso.gz
# appstore.field: PFS_ISO_STORAGE | Stockage des ISO | storage:iso | auto
# appstore.field: PFS_START | Démarrer la VM | checkbox | yes
#
# Variables facultatives (sinon le script pose les questions) :
#   PFS_VMID PFS_NAME PFS_CORES PFS_RAM PFS_DISK PFS_STORAGE PFS_ISO_STORAGE
#   PFS_WAN PFS_LAN_BRIDGES (ex. vmbr1,vmbr2 ; « none » = aucune carte LAN) PFS_START (yes/no)
#   PFS_LAN : ancien nom, un seul bridge LAN
#   PFS_ISO : netgate | download | url | https://…/image.iso[.gz] | volume existant (ex. local:iso/pfSense.iso)
#   PFS_ISO_URL : URL utilisée avec PFS_ISO=url
set -euo pipefail
export LC_ALL=C.UTF-8 LANG=C.UTF-8  # accents corrects dans la description de la VM

MIRROR="https://atxfiles.netgate.com/mirror/downloads"
Y=$'\e[33m'; G=$'\e[32m'; R=$'\e[31m'; B=$'\e[1m'; N=$'\e[0m'
info() { echo "${Y}» $*${N}"; }
ok()   { echo "${G}✔ $*${N}"; }
die()  { echo "${R}✖ $*${N}" >&2; exit 1; }

command -v qm >/dev/null || die "à lancer sur un hôte Proxmox VE"
INTERACTIVE=0
[ -t 0 ] && command -v whiptail >/dev/null && INTERACTIVE=1
[ "${APPSTORE_FORM:-0}" = 1 ] && INTERACTIVE=0   # le formulaire de l'App Store a déjà répondu
BT="pve-appstore · pfSense CE"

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

echo "${B}pfSense CE · nouvelle VM${N}"

# ---------------------------------------------------------------- ressources
NEXTID=$(pvesh get /cluster/nextid)
ask PFS_VMID  "ID de la VM" "$NEXTID"
[[ "$PFS_VMID" =~ ^[1-9][0-9]{2,8}$ ]] || die "ID invalide"
qm status "$PFS_VMID" >/dev/null 2>&1 && die "la VM $PFS_VMID existe déjà"
ask PFS_NAME  "Nom de la VM" "pfsense"
ask PFS_CORES "Nombre de vCPU" "2"
ask PFS_RAM   "RAM (Mo) — 1024 minimum, 2048 conseillé" "2048"
ask PFS_DISK  "Taille du disque (Go)" "16"
[[ "$PFS_CORES$PFS_RAM$PFS_DISK" =~ ^[0-9]+$ ]] || die "valeurs CPU / RAM / disque invalides"

# stockage du disque
mapfile -t ST < <(pvesm status --content images --enabled 1 2>/dev/null | awk 'NR>1{printf "%s\n%s · %.0f Go libres\n",$1,$2,$6/1048576}')
[ ${#ST[@]} -gt 0 ] || die "aucun stockage n'accepte les disques de VM (contenu « images »)"
choose PFS_STORAGE "Stockage du disque" "${ST[0]}" "${ST[@]}"

# ------------------------------------------------------------------- réseau
mapfile -t BR < <(ip -br link show type bridge | awk '{print $1}' | grep -v '^fwbr' || true)
if [ ${#BR[@]} -eq 0 ]; then
  echo "${R}Aucun bridge (vmbr…) sur cet hôte : la VM n'aurait aucune carte réseau.${N}"
  echo "Crée d'abord un bridge (Nœud > Système > Réseau), par exemple vmbr0 pour le WAN et vmbr1 pour le LAN."
  exit 1
fi
BRM=(); for b in "${BR[@]}"; do BRM+=("$b" "$(ip -br addr show "$b" | awk '{print $3}')"); done
choose PFS_WAN "Bridge de la carte WAN (vers Internet)" "${BR[0]}" "${BRM[@]}"
grep -qx "$PFS_WAN" <<<"$(printf '%s\n' "${BR[@]}")" || die "bridge WAN introuvable : $PFS_WAN"
# LAN : liste de bridges (une carte par bridge). Ancien paramètre PFS_LAN = un seul bridge.
PFS_LAN_BRIDGES=${PFS_LAN_BRIDGES:-${PFS_LAN:-}}
[ "$PFS_LAN_BRIDGES" = auto ] && PFS_LAN_BRIDGES=""
if [ -z "$PFS_LAN_BRIDGES" ]; then
  DEF_LAN=none; for b in "${BR[@]}"; do [ "$b" != "$PFS_WAN" ] && { DEF_LAN=$b; break; }; done
  BRM_LAN=("${BRM[@]}" "none" "pas de carte LAN (à ajouter plus tard)")
  choose PFS_LAN_BRIDGES "Bridge de la carte LAN (pour plusieurs LAN, relance avec PFS_LAN_BRIDGES=vmbr1,vmbr2…)" "$DEF_LAN" "${BRM_LAN[@]}"
fi
[ "$PFS_LAN_BRIDGES" = none ] && PFS_LAN_BRIDGES=""
IFS=',' read -r -a LANBR <<<"$PFS_LAN_BRIDGES"
for b in "${LANBR[@]}"; do
  grep -qx "$b" <<<"$(printf '%s\n' "${BR[@]}")" || die "bridge LAN introuvable : $b"
  [ "$b" != "$PFS_WAN" ] || die "le bridge WAN $PFS_WAN ne peut pas servir aussi de LAN"
done
[ ${#LANBR[@]} -le 30 ] || die "30 cartes LAN maximum"

# ---------------------------------------------------------------------- ISO
# Télécharge une image (.iso ou .iso.gz), vérifie son .sha256 s'il existe, la range dans le stockage ISO.
fetch_iso() { # fetch_iso <url>
  local url=$1 file name dir tmp want got sumname
  [[ "$url" =~ ^https://[A-Za-z0-9./_~%+-]+\.iso(\.gz)?$ ]] || die "URL refusée (https://…/*.iso ou *.iso.gz attendu) : $url"
  mapfile -t IST < <(pvesm status --content iso --enabled 1 | awk 'NR>1{print $1}')
  [ ${#IST[@]} -gt 0 ] || die "aucun stockage n'accepte les ISO"
  ISTM=(); for s in "${IST[@]}"; do ISTM+=("$s" "stockage ISO"); done
  choose PFS_ISO_STORAGE "Stockage où ranger l'ISO" "${IST[0]}" "${ISTM[@]}"
  tmp=$(mktemp -d); TMPDIRS+=("$tmp")
  file=${url##*/}
  # Le .sha256 de Netgate donne le vrai nom (utile pour les liens « -latest »)
  if curl -fsSL -o "$tmp/sum" "$url.sha256" 2>/dev/null; then
    want=$(grep -oE '[0-9a-f]{64}' "$tmp/sum" | head -1)
    sumname=$(sed -nE 's/^SHA256 \(([^)]+)\).*/\1/p' "$tmp/sum" | head -1)
    [ -n "$sumname" ] && [[ "$sumname" =~ ^[A-Za-z0-9._+-]+$ ]] && file=$sumname
  else
    echo "${Y}! pas de fichier .sha256 à côté de l'image : intégrité non vérifiée${N}"
  fi
  name=${file%.gz}
  dir=$(pvesm path "$PFS_ISO_STORAGE:iso/$name" 2>/dev/null | xargs -r dirname)
  [ -n "$dir" ] || die "impossible de trouver le dossier ISO de $PFS_ISO_STORAGE"
  if [ -f "$dir/$name" ]; then
    ok "$name déjà présente"
  else
    info "Téléchargement de $file"
    curl -fL --progress-bar -o "$tmp/$file" "$url"
    if [ -n "${want:-}" ]; then
      got=$(sha256sum "$tmp/$file" | cut -d' ' -f1)
      [ "$want" = "$got" ] || die "somme SHA-256 incorrecte, image rejetée"
      ok "somme SHA-256 vérifiée"
    fi
    if [[ "$file" == *.gz ]]; then
      info "Décompression"
      gunzip -c "$tmp/$file" > "$dir/$name.part"
    else
      mv "$tmp/$file" "$dir/$name.part"
    fi
    mv "$dir/$name.part" "$dir/$name"
    ok "ISO rangée dans $PFS_ISO_STORAGE:iso/$name"
  fi
  PFS_ISO="$PFS_ISO_STORAGE:iso/$name"
}
TMPDIRS=()
trap 'rm -rf "${TMPDIRS[@]}"' EXIT

NETGATE_DIR="https://files00.netgate.com/firmware/beta/snapshots/installer"
mapfile -t ISOS < <(for s in $(pvesm status --content iso --enabled 1 | awk 'NR>1{print $1}'); do
  pvesm list "$s" --content iso 2>/dev/null | awk 'NR>1{print $1}'; done | grep -iE 'pfsense|netgate' || true)
ISOM=("netgate" "Netgate Installer, dernier snapshot (en ligne, CE ou Plus)"
      "download" "pfSense CE, dernière ISO hors ligne publique (2.7.x)"
      "url" "Télécharger depuis une URL")
for i in "${ISOS[@]}"; do ISOM+=("$i" "déjà présente"); done
choose PFS_ISO "Image d'installation" "netgate" "${ISOM[@]}"

case "$PFS_ISO" in
  netgate)
    info "Recherche du dernier Netgate Installer"
    LATEST=$(curl -fsSL "$NETGATE_DIR/" | grep -oE 'netgate-installer-[0-9.]+(-[A-Z]+)?-amd64-latest\.iso\.gz' | sort -uV | tail -1)
    [ -n "$LATEST" ] || die "aucun Netgate Installer trouvé dans $NETGATE_DIR"
    fetch_iso "$NETGATE_DIR/$LATEST"
    echo "${Y}! Le Netgate Installer télécharge pfSense pendant l'installation : la carte WAN doit avoir accès à Internet.${N}"
    ;;
  download)
    info "Recherche de la dernière ISO pfSense CE sur $MIRROR"
    FILE=$(curl -fsSL "$MIRROR/" | grep -oE 'pfSense-CE-[0-9.]+-RELEASE-amd64\.iso\.gz' | sort -uV | tail -1)
    [ -n "$FILE" ] || die "aucune ISO trouvée sur le miroir"
    fetch_iso "$MIRROR/$FILE"
    ;;
  url)
    PFS_ISO_URL=${PFS_ISO_URL:-}
    ask PFS_ISO_URL "URL de l'image (https://…/*.iso ou *.iso.gz)" ""
    fetch_iso "$PFS_ISO_URL"
    ;;
  https://*)
    PFS_ISO_URL=$PFS_ISO; fetch_iso "$PFS_ISO_URL"
    ;;
esac

# ---------------------------------------------------------------- création
info "Création de la VM $PFS_VMID ($PFS_NAME)"
NET=(--net0 "virtio,bridge=$PFS_WAN,firewall=0")
i=1; for b in "${LANBR[@]}"; do NET+=("--net$i" "virtio,bridge=$b,firewall=0"); i=$((i+1)); done
qm create "$PFS_VMID" \
  --name "$PFS_NAME" \
  --ostype other \
  --machine q35 \
  --cpu host \
  --cores "$PFS_CORES" \
  --memory "$PFS_RAM" \
  --balloon 0 \
  --scsihw virtio-scsi-single \
  --scsi0 "$PFS_STORAGE:$PFS_DISK,discard=on,iothread=1" \
  --ide2 "$PFS_ISO,media=cdrom" \
  --boot "order=scsi0;ide2" \
  "${NET[@]}" \
  --onboot 1 \
  --tags "pfsense;firewall;appstore" \
  --description "pfSense CE créé par pve-appstore le $(date '+%d/%m/%Y %H:%M').
WAN : net0 ($PFS_WAN) · LAN : ${PFS_LAN_BRIDGES:-aucun}."
ok "VM $PFS_VMID créée"

ask PFS_START "Démarrer la VM maintenant ? (yes/no)" "yes"
if [ "$PFS_START" = "yes" ]; then
  qm start "$PFS_VMID" && ok "VM démarrée"
fi

cat <<EOF

${B}Étapes suivantes${N}
  1. Ouvre la console de la VM $PFS_VMID (noVNC) et suis l'installateur pfSense
     (Accepter > Install > Auto (ZFS) ou UFS > Reboot).
  2. Après le redémarrage, retire l'ISO : Matériel > Lecteur CD > « Ne pas utiliser de média ».
  3. Dans la console pfSense, vérifie l'affectation des interfaces :
     vtnet0 = WAN ($PFS_WAN)$(i=1; for b in "${LANBR[@]}"; do printf ', vtnet%s = LAN (%s)' "$i" "$b"; i=$((i+1)); done).
  4. Interface web : https://<IP LAN> (admin / pfsense), puis Système > Mise à jour
     pour passer à la dernière version.
EOF
