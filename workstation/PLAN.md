# Workstation boxes: design

Status: implemented (2026-11-30)

## Goal

Dev boxes that set themselves up. Asking for one ("spin me up a new box") runs
`create-vm.sh`. A few minutes later there is a named Ubuntu 26.04 box with the
full toolchain, reachable over NetBird, with nothing to configure by hand.
Boxes are cattle: rebuild or delete one at any time.

Decisions:

- **OS:** Ubuntu 26.04 LTS cloud image.
- **Where:** `pve1a`, storage `fast-pool`. `pve1d` has too little free memory.
- **Tooling:** shell scripts running `qm` over root SSH on the node. No
  OpenTofu, API token or Packer.
- **Network:** a dedicated, locked-down Workstations VLAN (12). VLAN 11
  ("Staff") is shared with phones and smart-home devices, so it can't be locked
  down for workstations.
- **Access:** NetBird. Each box joins with a shared reusable setup key and lands
  in `Workstation_Access`, which your devices can already reach.
- **Names:** fun names picked at random (otter, pickle, walrus, ...), unique
  across the cluster.
- **Not included:** backups (boxes are rebuildable), Fleet enrollment, and any
  migration of the old workstation's home directory.

## Why

- Fedora 44 support ends 2027-05-19, and nothing on the old workstation was
  reproducible.
- Everything shared one 8-core VM. On 2026-11-30, three idle Cupboard dev
  stacks used about 2.4 GiB RAM and 15 to 40% CPU. Separate boxes, plus a cap
  for dev stacks inside each one, keep tasks from starving each other.

## Design

### Disks

| Disk | Size | Contents | Lifecycle |
| --- | --- | --- | --- |
| `scsi0` (os) | 60 GiB | Ubuntu, Docker, system packages | Replaced by `rebuild-os.sh` |
| `scsi1` (home) | 100 GiB | `/home/frank` | Kept across rebuilds |

cloud-init snippets (in `/var/lib/vz/snippets` on the node, public keys only)
do three things:
- **User:** create `frank` (uid 1000).
- **Guest agent:** install `qemu-guest-agent`, so the node can read the box's
  DHCP address.
- **Home disk:** format it only when `blkid` finds no filesystem on it.

cloud-init's own `fs_setup` is not used, because with a whole-disk filesystem it
reformats on every new OS disk, even with `overwrite: false` (found while
testing the rebuild). `rebuild-os.sh` saves `/var/lib/netbird` to the home disk
and restores it, so a rebuilt box keeps its NetBird peer.

### setup.sh

It is idempotent and replaces everything that was set up by hand on the old
workstation:
- **Packages:** apt packages, Docker CE and NetBird from their own repos.
- **Logs:** journald and Docker log caps.
- **Tools:** `mise` with the versions in `mise.toml`, Rust through rustup, and
  sccache.
- **Agents:** Claude Code, Codex and the agent skill sources.
- **User units and PATH:** the user units, and the PATH for both services and
  shells.

### Keeping tasks from hogging a box

- **`devstacks.slice`:** Docker's `cgroup-parent`. All containers share
  `CPUQuota=400%`, `MemoryHigh=8G` and `MemoryMax=10G`.
- **`dev-stack-idle-stop`** (hourly): stops a Compose stack after 6 hours with
  no file changes and no real work in its checkout. A parked agent session
  doesn't count as work.

### Network and NetBird

See the VLAN and policy table in `README.md`. UniFi added the new network to
the exclusion list of the "Datacenter" switch port profile (the Proxmox host
ports), so it was removed from that list to carry VLAN 12 to the nodes.

The NetBird setup key is reusable, puts peers in `Workstation_Access`, and
expires 2027-11-30. It is stored only on `pve1a`
(`/root/workstation/netbird-setup-key`, root, 600), and `create-vm.sh` streams
it to the new box's `netbird up` over SSH.

## Cluster facts (2026-11-30)

| Node | Threads | RAM used / total | Runs |
| --- | --- | --- | --- |
| pve1a | 20 | 50 / 63 GiB | frank-workstation (1111), use1-master-01, use1-worker-01, use1-wings-01 |
| pve1c | 4 | 9 / 12 GiB | use1-master-03 |
| pve1d | 20 | 50 / 63 GiB | use1-master-02, use1-worker-02, use1-worker-03, ve-runner-01 |

`pve1b` is not in the cluster membership: 3 of 4 votes, still quorate.
