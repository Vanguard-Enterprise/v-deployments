#!/usr/bin/env bash
# Delete a box: its VM, both disks and its cloud-init snippets. Its NetBird
# peer stays listed (offline) until removed in NetBird.
#
#   ./destroy-vm.sh walrus          # asks first
#   ./destroy-vm.sh walrus --yes
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
. "$(dirname "$0")/lib.sh"

NAME=${1:?usage: destroy-vm.sh <name> [--yes]}
VMID=$(vmid_of "$NAME")
pve qm config "$VMID" | grep -q '^tags:.*workstation' ||
  { echo "VM $VMID ($NAME) is not tagged workstation; refusing." >&2; exit 1; }

if [[ "${2:-}" != --yes ]]; then
  read -r -p "Delete $NAME (VM $VMID) and its home disk for good? Type the name: " answer
  [[ "$answer" == "$NAME" ]] || exit 1
fi

log "deleting $NAME (VM $VMID)"
pve qm stop "$VMID" >/dev/null 2>&1 || true
pve qm destroy "$VMID" --purge 1 --destroy-unreferenced-disks 1
pve rm -f "$SNIPPETS/$NAME-user.yaml" "$SNIPPETS/$NAME-network.yaml"
echo "Remove the NetBird peer $NAME too (NetBird dashboard, or ask Claude)."
