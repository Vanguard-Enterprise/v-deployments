#!/usr/bin/env bash
# Replace a box's OS disk with a fresh Ubuntu image, keeping its home disk,
# VMID, MAC address (so its DHCP address) and NetBird peer. Docker images and
# volumes live on the OS disk, so dev stacks start empty afterwards.
#
#   ./rebuild-os.sh walrus
#
# Run it from another machine, not from the box being rebuilt.
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
. "$(dirname "$0")/lib.sh"

NAME=${1:?usage: rebuild-os.sh <name>}
VMID=$(vmid_of "$NAME")
home_vol=$(pve qm config "$VMID" | sed -n 's/^scsi1: \([^,]*\).*/\1/p')
[[ -n "$home_vol" ]] || { echo "$NAME has no home disk on scsi1" >&2; exit 1; }
IP=$(wait_ip)

log "saving the NetBird identity to the home disk"
# The peer key lives in /var/lib/netbird on the OS disk. Keeping it keeps the
# same NetBird peer and address after the rebuild.
ws 'sudo tar -C /var/lib -czf /home/.netbird-state.tgz netbird && sudo chmod 600 /home/.netbird-state.tgz'

log "stopping $NAME"
# The node forces the stop after 180 s itself, so an SSH error stops this
# script instead of turning into a forced stop.
pve qm shutdown "$VMID" --timeout 180 --forceStop 1

ensure_image
old_vol=$(attach_os_disk)
[[ "$old_vol" != "$home_vol" ]] || { echo "refusing: old OS disk is the home disk" >&2; exit 1; }

# Destroy only the old OS volume, found by its exact name among unused disks.
old_key=$(pve qm config "$VMID" | awk -v vol="$old_vol" -F'[:,] *' '$1 ~ /^unused[0-9]+$/ && ($2 ":" $3) == vol {print $1}')
if [[ -n "$old_key" ]]; then
  log "deleting old OS disk $old_vol"
  pve qm disk unlink "$VMID" --idlist "$old_key" --force
fi

log "starting $NAME"
pve qm start "$VMID"
IP=$(wait_ip)
wait_ssh
# Stop before anything else runs if the home disk did not survive.
ws 'sudo test -f /home/.netbird-state.tgz' || {
  echo "The home disk lost its contents during the rebuild. Stopping." >&2
  exit 1
}
run_setup

log "restoring the NetBird identity"
ws 'sudo tar -C /var/lib -xzf /home/.netbird-state.tgz && sudo systemctl restart netbird && sudo rm /home/.netbird-state.tgz'

log "$NAME is rebuilt: ssh $WS_USER@$NAME.$NETBIRD_DOMAIN"
