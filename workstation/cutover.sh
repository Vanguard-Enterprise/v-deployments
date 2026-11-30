#!/usr/bin/env bash
# Move from the old workstation to this one. First run prepare-cutover.sh on
# the old machine. Then run this ON THE NEW VM, from a plain SSH terminal (not
# from T3: T3 on the old machine is stopped part way):
#
#   ssh frank@10.1.11.31
#   ~/workstation/cutover.sh
#
# Steps:
#   1. Stop T3 and the user services on the old machine, so threads stop
#      changing.
#   2. Copy the home directory, except toolchains and caches that setup.sh
#      installs fresh for Ubuntu.
#   3. Copy the NetBird identity, so this machine keeps the old peer and its
#      NetBird IP (100.107.41.153).
#   4. Power off the old VM. It stays on Proxmox as the rollback.
#   5. Rerun setup.sh, then move this VM to the old LAN IP, name and full
#      memory, and restart it.
#
# Docker containers and volumes are not copied: dev stacks start empty.
set -euo pipefail

OLD=${OLD:-10.1.11.30}            # old workstation, LAN address
OLD_VMID=${OLD_VMID:-1111}
NEW_VMID=${NEW_VMID:-1112}
NODE=${NODE:-10.1.40.15}          # pve1a, where both VMs run
FINAL_IP=${FINAL_IP:-10.1.11.30}
FINAL_NAME=${FINAL_NAME:-frank-workstation}
FINAL_MEMORY_MIB=${FINAL_MEMORY_MIB:-24576}

here=$(cd "$(dirname "$0")" && pwd)
log() { printf '\n== %s\n' "$*"; }
# Host keys pinned by prepare-cutover.sh. Never accept an unknown key here.
known="$HOME/.ssh/cutover_known_hosts"
[[ -s "$known" ]] || { echo "Run prepare-cutover.sh on the old machine first." >&2; exit 1; }
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$known"
# $ssh_opts is split into separate options on purpose.
# shellcheck disable=SC2086,SC2029
old() { ssh $ssh_opts "frank@$OLD" "$@"; }
# shellcheck disable=SC2086,SC2029
pve() { ssh $ssh_opts "root@$NODE" "$@"; }

[[ "$(hostname)" != "$FINAL_NAME" ]] || { echo "Already cut over." >&2; exit 1; }
old true || { echo "Cannot reach the old workstation at $OLD." >&2; exit 1; }
pve true || { echo "Cannot reach the Proxmox node $NODE as root." >&2; exit 1; }

read -r -p "Stop T3 on $OLD and move to this machine? Type yes: " answer
[[ "$answer" == yes ]] || exit 1

log "stopping T3 and user services on the old machine"
# T3 runs agent sessions in their own t3code-*.scope units, outside
# t3code.service, so they are stopped too. Units that don't exist only make
# systemctl exit non-zero; the check below is what decides.
old 'systemctl --user stop t3code.service t3-lan-proxy.service t3-netbird-proxy.service \
  "t3code-*.scope" dev-disk-cleanup.timer claude-skill-sources.timer 2>/dev/null || true'
# list-units prints nothing when none of them runs, and fails (stopping this
# script) when SSH or the user's systemd cannot be reached.
still_running=$(old 'systemctl --user list-units --state=active --no-legend --plain \
  t3code.service t3-lan-proxy.service t3-netbird-proxy.service "t3code-*.scope"')
if [[ -n "$still_running" ]]; then
  printf 'Still running on %s, stopping here:\n%s\n' "$OLD" "$still_running" >&2
  exit 1
fi

log "copying the home directory"
# Toolchains, caches and loose binaries are left behind: setup.sh installs the
# Ubuntu versions through mise and rustup. The t3 launcher is kept, because
# it points into ~/.t3/runtime, which is copied.
rsync -aH --info=progress2 -e "ssh $ssh_opts" \
  --exclude='/.cache/' --exclude='/.nvm/' --exclude='/.rustup/' --exclude='/.cargo/' \
  --exclude='/go/' --exclude='/.dotnet/' --exclude='/bin/' \
  --exclude='/.local/share/mise/' --exclude='/.config/mise/' \
  --include='/.local/bin/t3' --exclude='/.local/bin/*' \
  --exclude='/.vscode-server/' --exclude='/.claude.json.tmp.*' \
  "frank@$OLD:/home/frank/" /home/frank/

log "copying the NetBird identity"
old 'sudo tar -C /var/lib -czf - netbird' | sudo tar -C /var/lib -xzf -
sudo systemctl enable netbird >/dev/null 2>&1 || true

log "powering off the old VM ($OLD_VMID)"
# The node forces the stop after 180 s itself, so an SSH error stops this
# script instead of turning into a forced stop.
pve qm shutdown "$OLD_VMID" --timeout 180 --forceStop 1

log "rerunning setup.sh"
"$here/setup.sh"

log "moving to $FINAL_IP as $FINAL_NAME with $((FINAL_MEMORY_MIB / 1024)) GiB"
# Update the cloud-init snippets on the node, so later OS rebuilds keep the
# final address and name, then apply the same change to this running system.
cur_ip=$(hostname -I | awk '{print $1}')
snippets=$(pve qm config "$NEW_VMID" | sed -n 's/^cicustom: //p' | tr ',' '\n' | sed -n 's#.*=local:snippets/##p' | tr '\n' ' ')
[[ -n "$snippets" ]] || { echo "VM $NEW_VMID has no cloud-init snippets (cicustom)." >&2; exit 1; }
for f in $snippets; do
  pve "sed -i -e 's#^hostname: .*#hostname: $FINAL_NAME#' -e 's#$cur_ip/8#$FINAL_IP/8#' /var/lib/vz/snippets/$f"
done
sudo hostnamectl set-hostname "$FINAL_NAME"
sudo sed -i "s#$cur_ip/8#$FINAL_IP/8#" /etc/netplan/50-cloud-init.yaml
# sed succeeds even when nothing matched, so check that each change landed.
applied=1
sudo grep -q "$FINAL_IP/8" /etc/netplan/50-cloud-init.yaml || applied=0
for f in $snippets; do
  case "$f" in
    *network.yaml) pve "grep -q '$FINAL_IP/8' /var/lib/vz/snippets/$f" || applied=0 ;;
    *user.yaml) pve "grep -qx 'hostname: $FINAL_NAME' /var/lib/vz/snippets/$f" || applied=0 ;;
  esac
done
if ((!applied)); then
  echo "The address or name change did not apply (address was $cur_ip). Nothing" >&2
  echo "was restarted: fix /etc/netplan/50-cloud-init.yaml and the snippets" >&2
  echo "($snippets) on $NODE by hand." >&2
  exit 1
fi

# The node stops this VM, raises its memory, renames it and starts it again.
# It runs detached on the node, because this machine is the one restarting.
# If the shutdown fails, nothing else runs: the VM keeps running on $cur_ip.
# A failed qm set still starts the VM, with its old name and memory.
pve "nohup bash -c 'qm shutdown $NEW_VMID --timeout 180 --forceStop 1 || exit 1; \
  qm set $NEW_VMID --memory $FINAL_MEMORY_MIB --name $FINAL_NAME; qm start $NEW_VMID' \
  >/var/log/workstation-cutover.log 2>&1 &"

log "restarting: reconnect with ssh frank@$FINAL_IP in about 2 minutes"
echo "The node logs this restart to /var/log/workstation-cutover.log on $NODE."
echo "If $FINAL_IP does not answer, the shutdown failed and this VM is still on $cur_ip."
echo "After reconnecting, check that VM $NEW_VMID is named $FINAL_NAME with $((FINAL_MEMORY_MIB / 1024)) GiB."
echo "The old VM $OLD_VMID stays stopped on Proxmox as a rollback. To roll back,"
echo "stop VM $NEW_VMID first: both use $FINAL_IP and the same NetBird peer."
