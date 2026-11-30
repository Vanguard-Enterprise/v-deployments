# Shared by create-vm.sh and rebuild-os.sh. Source it; don't run it.
# shellcheck shell=bash

NODE=${NODE:-10.1.40.15}          # pve1a
VMID=${VMID:-1112}
NAME=${NAME:-frank-workstation}
IP=${IP:-10.1.11.31}
STORAGE=${STORAGE:-fast-pool}
CORES=${CORES:-8}
MEMORY_MIB=${MEMORY_MIB:-24576}
OS_DISK_GB=${OS_DISK_GB:-60}
HOME_DISK_GB=${HOME_DISK_GB:-120}
WS_USER=frank

IMAGE_BASE=https://cloud-images.ubuntu.com/releases/26.04/release
IMAGE_FILE=ubuntu-26.04-server-cloudimg-amd64.img
IMAGE_DIR=/var/lib/vz/workstation-images
SNIPPETS=/var/lib/vz/snippets

# Commands inside $(...) stop the script on failure too, like everywhere else.
shopt -s inherit_errexit

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

log() { printf '\n== %s\n' "$*" >&2; }
pve() { ssh -o BatchMode=yes "root@$NODE" "$@"; }
ws() { ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$WS_USER@$IP" "$@"; }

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

# The cloud-init snippets: user, home disk and static network. They hold only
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
EOF
  pve "cat > $SNIPPETS/$NAME-network.yaml" <<EOF
version: 2
ethernets:
  lan:
    match:
      macaddress: "$mac"
    set-name: ens18
    addresses: [$IP/8]
    routes:
      - {to: default, via: 10.1.11.1}
      - {to: 10.1.40.0/24, via: 10.1.11.1}
    nameservers:
      addresses: [1.1.1.1]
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
  log "setup.sh on $IP"
  rsync -a --delete --exclude PLAN.md "$here/" "$WS_USER@$IP:workstation/"
  ws ./workstation/setup.sh
}
