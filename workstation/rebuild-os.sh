#!/usr/bin/env bash
# Replace the workstation's OS disk with a fresh Ubuntu image, keeping the home
# disk, the VMID, the MAC address and the IP. Docker images and volumes live
# on the OS disk, so dev stacks start empty afterwards.
#
#   VMID=1112 IP=10.1.11.30 ./rebuild-os.sh
#
# Run it from another machine, not from the workstation being rebuilt.
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
. "$(dirname "$0")/lib.sh"

pve qm status "$VMID" >/dev/null || { echo "VM $VMID not found on $NODE" >&2; exit 1; }
home_vol=$(pve qm config "$VMID" | sed -n 's/^scsi1: \([^,]*\).*/\1/p')
[[ -n "$home_vol" ]] || { echo "VM $VMID has no home disk on scsi1" >&2; exit 1; }

log "saving the NetBird identity to the home disk"
# The peer key lives in /var/lib/netbird on the OS disk. Keeping it keeps the
# same NetBird peer and IP after the rebuild.
ws 'sudo tar -C /var/lib -czf /home/.netbird-state.tgz netbird && sudo chmod 600 /home/.netbird-state.tgz'

log "stopping VM $VMID"
pve qm shutdown "$VMID" --timeout 180 || pve qm stop "$VMID"

ensure_image
old_vol=$(attach_os_disk)
[[ "$old_vol" != "$home_vol" ]] || { echo "refusing: old OS disk is the home disk" >&2; exit 1; }

# Destroy only the old OS volume, found by its exact name among unused disks.
old_key=$(pve qm config "$VMID" | awk -v vol="$old_vol" -F'[:,] *' '$1 ~ /^unused[0-9]+$/ && ($2 ":" $3) == vol {print $1}')
if [[ -n "$old_key" ]]; then
  log "deleting old OS disk $old_vol"
  pve qm disk unlink "$VMID" --idlist "$old_key" --force
fi

log "starting VM $VMID"
pve qm start "$VMID"
wait_ssh
# Stop before anything else runs if the home disk did not survive.
ws 'sudo test -f /home/.netbird-state.tgz' || {
  echo "The home disk lost its contents during the rebuild. Stopping." >&2
  exit 1
}
run_setup

log "restoring the NetBird identity"
ws 'sudo tar -C /var/lib -xzf /home/.netbird-state.tgz && sudo systemctl restart netbird && sudo rm /home/.netbird-state.tgz'

log "done: ssh $WS_USER@$IP"
