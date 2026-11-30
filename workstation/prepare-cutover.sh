#!/usr/bin/env bash
# Run ON THE OLD WORKSTATION before cutover.sh. It gives the new VM this
# machine's SSH key, so cutover.sh (which runs on the new VM) can reach this
# machine and the Proxmox node as root. The key moves to the new VM with the
# rest of the home directory anyway; this only does it first.
#
#   ./prepare-cutover.sh            # new VM at 10.1.11.31
#
# OLD and NODE must match the values cutover.sh uses.
set -euo pipefail
NEW=${NEW:-10.1.11.31}
OLD=${OLD:-10.1.11.30}            # this machine, as cutover.sh reaches it
NODE=${NODE:-10.1.40.15}          # pve1a
key="$HOME/.ssh/id_ed25519"

# Let the new VM, holding this key, log in here.
grep -qF "$(cut -d' ' -f2 "$key.pub")" "$HOME/.ssh/authorized_keys" ||
  cat "$key.pub" >>"$HOME/.ssh/authorized_keys"

scp -q "$key" "$key.pub" "frank@$NEW:.ssh/"

# Give the new VM the host keys this machine already trusts, so it never
# accepts one blindly. They go in their own file: cutover.sh copies this
# machine's ~/.ssh over the new VM's, and that copy has no key for this
# machine itself. The old machine has no file of this name, so it survives.
{
  ssh-keygen -F "$NODE" | grep -v '^#'
  sed "s/^/$OLD /" /etc/ssh/ssh_host_ed25519_key.pub
} | ssh "frank@$NEW" 'cat > ~/.ssh/cutover_known_hosts'

opts="-o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=~/.ssh/cutover_known_hosts"
# $OLD, $NODE and $opts are known here, so they expand here on purpose.
# shellcheck disable=SC2029
if ssh "frank@$NEW" "chmod 600 ~/.ssh/id_ed25519 && \
  ssh $opts frank@$OLD true && ssh $opts root@$NODE true"; then
  echo "Ready: run ~/workstation/cutover.sh on $NEW."
else
  echo "Not ready: the new VM cannot reach $OLD or $NODE over SSH." >&2
  exit 1
fi
