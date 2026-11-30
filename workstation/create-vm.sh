#!/usr/bin/env bash
# Spin up a new workstation box: Ubuntu 26.04 on the Workstations VLAN, set up
# by setup.sh, and joined to NetBird. Run from any machine with root SSH to the
# Proxmox node.
#
#   ./create-vm.sh            # picks a free fun name
#   ./create-vm.sh walrus     # or name it yourself
#
# Size: CORES, MEMORY_MIB, HOME_DISK_GB (defaults in lib.sh: 4 cores, 8 GiB).
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
. "$(dirname "$0")/lib.sh"

NAME=${1:-$(pick_name)}
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || { echo "Use a lowercase name: letters, digits, dashes." >&2; exit 1; }
if cluster_vms | awk '{print $2}' | grep -qx "$NAME"; then
  echo "A VM named $NAME already exists." >&2
  exit 1
fi
VMID=$(pick_vmid)

# Checked before anything is created, so a failure leaves no half-made VM.
ssh_keys >/dev/null
check_capacity
pve test -s "$NETBIRD_KEY_FILE" || { echo "No NetBird setup key at $NODE:$NETBIRD_KEY_FILE." >&2; exit 1; }
ensure_image

# --balloon equal to --memory: the box never shrinks, but the balloon device
# gives Proxmox real usage figures and hands freed guest pages back to the
# host. With --balloon 0, Proxmox shows the box as full once its page cache
# has touched every page.
log "creating $NAME (VM $VMID) on $NODE: $CORES cores, $((MEMORY_MIB / 1024)) GiB"
pve qm create "$VMID" --name "$NAME" --ostype l26 --machine q35 --bios ovmf \
  --efidisk0 "$STORAGE:1,efitype=4m,pre-enrolled-keys=0" \
  --cpu host --cores "$CORES" --memory "$MEMORY_MIB" --balloon "$MEMORY_MIB" \
  --scsihw virtio-scsi-single \
  --scsi1 "$STORAGE:$HOME_DISK_GB,discard=on,iothread=1,ssd=1" \
  --ide2 "$STORAGE:cloudinit" \
  --net0 "virtio,bridge=vmbr0,tag=$VLAN,firewall=1" \
  --agent enabled=1 --serial0 socket --vga serial0 --onboot 1 \
  --tags workstation >/dev/null

mac=$(pve qm config "$VMID" | sed -n 's/^net0: virtio=\([^,]*\).*/\1/p')
write_snippets "${mac,,}"
attach_os_disk >/dev/null

log "starting $NAME"
pve qm start "$VMID"
IP=$(wait_ip)
wait_ssh
run_setup
join_netbird

log "$NAME is ready"
echo "  ssh $WS_USER@$NAME.$NETBIRD_DOMAIN    (LAN $IP, VM $VMID on $NODE)"
