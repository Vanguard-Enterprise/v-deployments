#!/usr/bin/env bash
# Run ON THE OLD WORKSTATION before cutover.sh. It gives the new VM this
# machine's SSH key, so cutover.sh (which runs on the new VM) can reach this
# machine and the Proxmox node as root. The key moves to the new VM with the
# rest of the home directory anyway; this only does it first.
#
#   ./prepare-cutover.sh            # new VM at 10.1.11.31
set -euo pipefail
NEW=${NEW:-10.1.11.31}
key="$HOME/.ssh/id_ed25519"
old_ip=$(hostname -I | awk '{print $1}')

# Let the new VM, holding this key, log in here.
grep -qF "$(cut -d' ' -f2 "$key.pub")" "$HOME/.ssh/authorized_keys" ||
  cat "$key.pub" >>"$HOME/.ssh/authorized_keys"

scp -q "$key" "$key.pub" "frank@$NEW:.ssh/"
# $old_ip is this machine, so it expands here on purpose.
# shellcheck disable=SC2029
ssh "frank@$NEW" "chmod 600 ~/.ssh/id_ed25519 && \
  ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new frank@$old_ip true && \
  ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@10.1.40.15 true" &&
  echo "Ready: run ~/workstation/cutover.sh on $NEW."
