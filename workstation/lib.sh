# Shared by create-vm.sh, rebuild-os.sh and destroy-vm.sh. Source it; don't run it.
# shellcheck shell=bash

NODE=${NODE:-10.1.40.15}          # pve1a
STORAGE=${STORAGE:-fast-pool}
VLAN=${VLAN:-12}                  # Workstations VLAN, 10.1.12.0/24, DHCP
CORES=${CORES:-4}
MEMORY_MIB=${MEMORY_MIB:-8192}
OS_DISK_GB=${OS_DISK_GB:-60}
HOME_DISK_GB=${HOME_DISK_GB:-100}
# Memory the node keeps free after a new box starts, so the Talos nodes on it
# are never squeezed.
NODE_RESERVE_MIB=${NODE_RESERVE_MIB:-4096}
FIRST_VMID=1200
WS_USER=frank
NETBIRD_KEY_FILE=/root/workstation/netbird-setup-key   # on the node, root-only
# shellcheck disable=SC2034  # used by the scripts that source this file
NETBIRD_DOMAIN=intra.vngenterprise.com
NETBIRD_URL=https://netbird.vngenterprise.com:443   # self-hosted management

IMAGE_BASE=https://cloud-images.ubuntu.com/releases/26.04/release
IMAGE_FILE=ubuntu-26.04-server-cloudimg-amd64.img
IMAGE_DIR=/var/lib/vz/workstation-images
SNIPPETS=/var/lib/vz/snippets

# Names for new boxes. One is picked at random among those no VM uses yet.
FUN_NAMES=(
  otter pickle waffle biscuit noodle pebble mango gizmo sprocket quokka
  wombat tofu nacho dumpling pretzel muffin walrus narwhal platypus kiwi
  marmot badger puffin gecko yeti taco bagel crumpet comet pixel
  bramble clover juniper maple hazel pancake churro gumbo meatball sushi
)

# Commands inside $(...) stop the script on failure too, like everywhere else.
shopt -s inherit_errexit

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

log() { printf '\n== %s\n' "$*" >&2; }
# One shared SSH connection per host for the whole run. A box build makes
# dozens of SSH calls, and the gateway's intrusion prevention blocks a source
# that opens that many SSH connections in a burst.
mkdir -p "$HOME/.ssh/cm"
SSH_MUX=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/cm/%r@%h:%p" -o ControlPersist=120)
pve() { ssh -o BatchMode=yes "${SSH_MUX[@]}" "root@$NODE" "$@"; }
# Boxes get their address from DHCP, so an address can move to a new box:
# host keys for it are replaced, never trusted across boxes.
ws() { ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "${SSH_MUX[@]}" "$WS_USER@$IP" "$@"; }

# Every VM in the cluster as "vmid name node" lines.
cluster_vms() {
  pve pvesh get /cluster/resources --type vm --output-format json |
    python3 -c 'import sys,json
for v in json.load(sys.stdin): print(v["vmid"], v.get("name",""), v["node"])'
}

pick_name() {
  local used free
  used=$(cluster_vms | awk '{print $2}')
  free=$(printf '%s\n' "${FUN_NAMES[@]}" | { grep -vxF -f <(printf '%s\n' "$used") || true; })
  [[ -n "$free" ]] || { echo "Every name in FUN_NAMES is taken; pass a name." >&2; return 1; }
  shuf -n1 <<<"$free"
}

pick_vmid() {
  local used id=$FIRST_VMID
  used=$(cluster_vms | awk '{print $1}')
  while grep -qx "$id" <<<"$used"; do id=$((id + 1)); done
  echo "$id"
}

# VMID of the VM with this name. Fails when there is none.
vmid_of() {
  local id
  id=$(cluster_vms | awk -v n="$1" '$2 == n {print $1}')
  [[ -n "$id" ]] || { echo "No VM named $1." >&2; return 1; }
  echo "$id"
}

# Refuse to start a box that would leave the node short of memory.
check_capacity() {
  local avail_mib
  avail_mib=$(pve "awk '/^MemAvailable:/ {print int(\$2 / 1024)}' /proc/meminfo")
  if ((avail_mib < MEMORY_MIB + NODE_RESERVE_MIB)); then
    echo "$NODE has ${avail_mib} MiB free; a ${MEMORY_MIB} MiB box needs" \
      "$((MEMORY_MIB + NODE_RESERVE_MIB)) MiB to keep ${NODE_RESERVE_MIB} MiB in reserve." >&2
    return 1
  fi
}

# Download the Ubuntu cloud image to the node, or refresh it when Ubuntu has
# published a new build. The checksum is always verified.
ensure_image() {
  log "Ubuntu image on $NODE"
  pve bash -s -- "$IMAGE_BASE" "$IMAGE_FILE" "$IMAGE_DIR" <<'EOF'
set -euo pipefail
base=$1 file=$2 dir=$3
mkdir -p "$dir" && cd "$dir"
wget -q "$base/SHA256SUMS" -O SHA256SUMS
if ! sha256sum -c --ignore-missing --status SHA256SUMS 2>/dev/null || [[ ! -f "$file" ]]; then
  echo "downloading $file"
  wget -q "$base/$file" -O "$file.part" && mv "$file.part" "$file"
fi
sha256sum -c --ignore-missing SHA256SUMS
EOF
}

# Public keys that may log in as frank: this machine's key and the keys that
# may log in here. Fails when there are none.
ssh_keys() {
  local keys
  keys=$({ cat "$HOME/.ssh/authorized_keys" "$HOME/.ssh/id_ed25519.pub" 2>/dev/null || true; } |
    { grep -E '^(ssh-|ecdsa-|sk-)' || true; } | sort -u | sed 's/^/      - /')
  [[ -n "$keys" ]] || { echo "No SSH public keys found in ~/.ssh." >&2; return 1; }
  printf '%s\n' "$keys"
}

# The cloud-init snippets: user, home disk and DHCP network. They hold only
# public keys, so they can live in the node's snippets folder.
write_snippets() {
  local mac=$1 keys
  keys=$(ssh_keys)
  log "cloud-init snippets"
  pve "cat > $SNIPPETS/$NAME-user.yaml" <<EOF
#cloud-config
hostname: $NAME
manage_etc_hosts: true
# Format the home disk only when it has no filesystem at all. Not fs_setup:
# with partition: none, cloud-init skips its existing-filesystem check and
# reformats on every new OS disk, even with overwrite: false.
bootcmd:
  - [sh, -c, 'd=/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1; blkid "\$d" >/dev/null || mkfs.ext4 -q -L home "\$d"']
mounts:
  - [LABEL=home, /home, ext4, "defaults,discard,nofail", "0", "2"]
users:
  - name: $WS_USER
    uid: 1000
    groups: [sudo]
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
    ssh_authorized_keys:
$keys
# The node reads the box's DHCP address through the guest agent, which the
# Ubuntu cloud image does not ship.
packages: [qemu-guest-agent]
runcmd:
  - [systemctl, enable, --now, qemu-guest-agent]
EOF
  pve "cat > $SNIPPETS/$NAME-network.yaml" <<EOF
version: 2
ethernets:
  lan:
    match:
      macaddress: "$mac"
    set-name: ens18
    dhcp4: true
    # Internal names (vngenterprise.com) resolve through NetBird's DNS. A
    # search domain on the LAN link would send them to the gateway instead.
    dhcp4-overrides:
      use-domains: false
EOF
  pve qm set "$VMID" --cicustom "user=local:snippets/$NAME-user.yaml,network=local:snippets/$NAME-network.yaml" >/dev/null
}

# Import the cloud image as a new disk and attach it as scsi0. Prints the
# volume that scsi0 had before, if any.
attach_os_disk() {
  local before unused_before new
  before=$(pve qm config "$VMID" | sed -n 's/^scsi0: \([^,]*\).*/\1/p')
  unused_before=$(pve qm config "$VMID" | sed -n 's/^unused[0-9]*: \([^,]*\).*/\1/p')
  log "OS disk from $IMAGE_FILE"
  pve qm disk import "$VMID" "$IMAGE_DIR/$IMAGE_FILE" "$STORAGE" --format raw >/dev/null
  # The new volume is the one unused disk that was not there before the import.
  new=$(pve qm config "$VMID" | sed -n 's/^unused[0-9]*: \([^,]*\).*/\1/p' |
    { grep -vxF -e "${unused_before:-none}" || true; })
  [[ -n "$new" && "$new" != *$'\n'* ]] || {
    echo "Expected exactly one newly imported disk, found: ${new:-none}" >&2
    exit 1
  }
  pve qm set "$VMID" --scsi0 "$new,discard=on,iothread=1,ssd=1" --boot order=scsi0 >/dev/null
  pve qm resize "$VMID" scsi0 "${OS_DISK_GB}G" >/dev/null
  echo "$before"
}

# The box's DHCP address, read through the qemu guest agent. Waits for it.
wait_ip() {
  log "waiting for $NAME to get an address"
  local ip
  for _ in $(seq 120); do
    ip=$(pve qm guest cmd "$VMID" network-get-interfaces 2>/dev/null | python3 -c 'import sys,json
try: d=json.load(sys.stdin)
except ValueError: sys.exit()
for i in d:
    if i.get("name")=="ens18":
        for a in i.get("ip-addresses",[]):
            if a.get("ip-address-type")=="ipv4": print(a["ip-address"]); sys.exit()' || true)
    [[ -n "$ip" ]] && { echo "$ip"; return 0; }
    sleep 5
  done
  echo "$NAME has no address after 10 minutes (is VLAN $VLAN allowed on the node's switch port profile?)" >&2
  return 1
}

wait_ssh() {
  log "waiting for SSH on $IP"
  ssh-keygen -R "$IP" >/dev/null 2>&1 || true
  for _ in $(seq 60); do
    if ws true 2>/dev/null; then
      # Exit code 2 means "done with recoverable errors": show it, don't fail.
      ws cloud-init status --wait --long || true
      return 0
    fi
    sleep 5
  done
  echo "no SSH on $IP after 5 minutes" >&2
  exit 1
}

run_setup() {
  log "setup.sh on $NAME"
  rsync -a --delete --exclude PLAN.md -e "ssh ${SSH_MUX[*]}" "$here/" "$WS_USER@$IP:workstation/"
  copy_t3
  ws ./workstation/setup.sh
}

# T3 has no public download here, so a new box gets the version this machine
# runs. ~/.local/bin/t3 is a launcher that execs the real binary, which needs
# the rest of its version folder (node_modules, lib, client) beside it.
copy_t3() {
  local bin dir rel
  bin=$(sed -n "s/^exec '\\([^']*\\)'.*/\\1/p" "$HOME/.local/bin/t3" 2>/dev/null || true)
  [[ -x "$bin" ]] || return 0
  ws test -x .local/bin/t3 && return 0
  dir=$(dirname "$bin")
  rel=${dir#"$HOME"/}
  log "copying t3 $(basename "$dir")"
  ws mkdir -p "$(dirname "$rel")"
  rsync -a -e "ssh ${SSH_MUX[*]}" "$dir/" "$WS_USER@$IP:$rel/"
  ws "$rel/t3" install >/dev/null
  # Its headless Chrome too, so setup.sh can install the sandbox profile for
  # it and agents need no download on first use.
  if [[ -d "$HOME/.t3/tools/chrome-headless-shell" ]]; then
    ws mkdir -p .t3/tools
    rsync -a -e "ssh ${SSH_MUX[*]}" "$HOME/.t3/tools/chrome-headless-shell" "$WS_USER@$IP:.t3/tools/"
  fi
}

# Join NetBird with the shared setup key, which never leaves the node and the
# box's root-only stdin. The key puts the box in the Workstation_Access group.
join_netbird() {
  log "joining NetBird as $NAME"
  # NetBird does not strip a trailing newline from a key file.
  pve "tr -d '\\n' < $NETBIRD_KEY_FILE" |
    ws "sudo sh -c 'umask 077; cat > /root/.netbird-key' &&
      sudo netbird up --management-url $NETBIRD_URL \\
        --setup-key-file /root/.netbird-key --hostname $NAME >/dev/null;
      rc=\$?; sudo rm -f /root/.netbird-key; [ \$rc = 0 ] &&
      sudo netbird status | grep -E '^(Management|NetBird IP|FQDN):'"
}
