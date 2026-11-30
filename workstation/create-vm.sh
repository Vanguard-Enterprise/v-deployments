#!/usr/bin/env bash
# Create the workstation VM on a Proxmox node, then configure it with setup.sh.
#
#   ./create-vm.sh
#
# Settings come from environment variables; see the defaults at the top of
# lib.sh (node pve1a, VMID 1112, IP 10.1.11.31, storage fast-pool, 8 cores,
# 24 GiB). Needs root SSH to the node. Refuses to touch an existing VMID.
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
. "$(dirname "$0")/lib.sh"

if pve qm status "$VMID" >/dev/null 2>&1; then
  echo "VM $VMID already exists on the cluster. Use rebuild-os.sh for it." >&2
  exit 1
fi

# Checked before anything is created, so a missing key leaves no half-made VM.
ssh_keys >/dev/null
ensure_image

log "creating VM $VMID ($NAME) on $NODE"
pve qm create "$VMID" --name "$NAME" --ostype l26 --machine q35 --bios ovmf \
  --efidisk0 "$STORAGE:1,efitype=4m,pre-enrolled-keys=0" \
  --cpu host --cores "$CORES" --memory "$MEMORY_MIB" --balloon 0 \
  --scsihw virtio-scsi-single \
  --scsi1 "$STORAGE:$HOME_DISK_GB,discard=on,iothread=1,ssd=1" \
  --ide2 "$STORAGE:cloudinit" \
  --net0 virtio,bridge=vmbr0,tag=11,firewall=1 \
  --agent enabled=1 --serial0 socket --vga serial0 --onboot 1 \
  --tags workstation >/dev/null

mac=$(pve qm config "$VMID" | sed -n 's/^net0: virtio=\([^,]*\).*/\1/p')
write_snippets "${mac,,}"
attach_os_disk >/dev/null

log "starting VM $VMID"
pve qm start "$VMID"
wait_ssh
run_setup

log "done: ssh $WS_USER@$IP"
