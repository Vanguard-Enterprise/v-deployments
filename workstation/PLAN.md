# Workstation rebuild plan

Status: implemented, cutover pending (2026-11-30)

## Goal

Make `frank-workstation` easy to replace. A new workstation should be built from
this repository in under 30 minutes. A rebuild keeps the home disk, so no
logins are needed. Replacement should be a routine operation, not a rescue.

Decisions made:

- **OS:** Ubuntu 26.04 LTS cloud image.
- **Budget:** 8 vCPU and 24 GiB RAM in total for dev workloads on PVE1. This is
  today's VM size.
- **Shape:** one workstation that can be rebuilt on demand, not a fleet of
  disposable boxes. The same definition can create a second box later if the
  budget grows.
- **Placement:** `pve1a`, storage `fast-pool`, where the workstation runs today.
  `pve1d` has only 12 GiB free.
- **Tooling:** shell scripts that run `qm` over SSH as root on the Proxmox node.
  No OpenTofu, API token, state backend or Packer: for one machine that is
  rebuilt a few times a year, they add more to maintain than they save.
- **Fleet:** the new box is not enrolled. `orbit` and `fleet-osquery` are
  dropped.

## Why now

- Fedora 44 support ends 2027-05-19, so this VM needs a rebuild within the next
  five months regardless.
- Nothing on the box is reproducible today. Packages, `~/.local/bin` binaries,
  user systemd units, Docker and journald caps, and the T3 proxy units were all
  set up by hand.
- Tasks compete for the same 8 cores. On 2026-11-30, three Cupboard dev stacks
  had been running for 5 days, using about 2.4 GiB RAM and a steady 15 to 40%
  CPU while idle. The 5-minute CPU pressure average reached about 18%. CPU steal
  was 0.1%, so the contention is inside the VM, not on the Proxmox host.

## Design

### 1. Two disks: disposable OS, persistent home

| Disk | Size | Contents | Lifecycle |
| --- | --- | --- | --- |
| `scsi0` (os) | 60 GiB | Ubuntu, Docker (`/var/lib/docker`), system packages | Replaced on every rebuild |
| `scsi1` (home) | 120 GiB | `/home/frank`: projects, `~/.t3`, `~/.claude`, `~/.codex`, caches | Kept across rebuilds |

- **Replace OS (normal):** `rebuild-os.sh` stops the VM, deletes only `scsi0`,
  imports a fresh Ubuntu image as the new `scsi0`, boots, and reruns
  `setup.sh`. The VMID, MAC address, LAN IP and home disk all stay the same.
  Threads, worktrees and unpushed work survive.
- **Fresh start (disaster or cleanup):** `create-vm.sh` with an empty home
  disk, then the logins in `README.md`.

Docker data stays on the OS disk on purpose: dev stacks and images are
reproducible, and leaving them out of `home` keeps that disk small.

### 2. Scripts

See `README.md` for usage. `create-vm.sh` and `rebuild-os.sh` run `qm` over
root SSH on the node. The VM is 8 vCPU, 24 GiB with no ballooning, `cpu: host`,
OVMF, on vmbr0 VLAN 11 with the same static addressing as today (`/8`, gateway
10.1.11.1, route to 10.1.40.0/24, DNS 1.1.1.1).

- The Ubuntu image is cached on the node in `/var/lib/vz/workstation-images`
  and checked against Ubuntu's `SHA256SUMS` every run. It is imported with
  `qm disk import`, so the `local` storage config is unchanged.
- cloud-init snippets (in `/var/lib/vz/snippets`, public keys only) create the
  `frank` user (uid 1000), format the home disk only when `blkid` finds no
  filesystem on it (label `home`), and mount it on `/home`. cloud-init's own
  `fs_setup` is not used: with a whole-disk filesystem it reformats on every new
  OS disk, even with `overwrite: false` (found while testing the rebuild).
- `rebuild-os.sh` saves `/var/lib/netbird` to the home disk before the
  rebuild and restores it afterwards, so the NetBird peer and IP survive.

`setup.sh` replaces everything that is set up by hand today:

| Section | Contents |
| --- | --- |
| Base | Packages (git, ripgrep, fzf, jq, tmux, htop, build-essential, ShellCheck, dnsutils, ...), zram, journald 500M cap, unattended security upgrades |
| Docker | Docker CE from Docker's apt repo, today's `daemon.json` (live-restore, 50m x3 logs, builder GC 5GB), `devstacks.slice` as the cgroup parent (section 3) |
| NetBird | NetBird apt repo and client |
| Dev tools | `mise` with `mise.toml` pinning node 24, pnpm, go, uv, kubectl, helm, kustomize, talosctl, argocd, openbao, yq, gh, linkerd. Rust through rustup, plus sccache and its config. Replaces nvm and the loose binaries in `~/.local/bin`. |
| Agents | Claude Code (native installer), Codex (through mise), the agent skill sources. User units: `claude-skill-sources.timer`, `dev-disk-cleanup.timer`, `dev-stack-idle-stop.timer`, the T3 `loopback-host.conf` drop-in |
| T3 proxy | `systemd-socket-proxyd` socket units on the NetBird and LAN addresses, replacing the two Node one-liner proxies. T3 itself arrives with the home directory. |

Scripts that live in `~/.local/bin` today (`dev-disk-cleanup`,
`update-claude-skill-sources`) move into `workstation/files/` so they are
versioned.

Left out on purpose: Fleet (`orbit`, `fleet-osquery`), cockpit, abrt, sssd and
freeipa-client, open-vm-tools, hardware firmware packages, and podman.

### 3. Stopping tasks from hogging the box

Splitting the 8 vCPU into several VMs would not add capacity. Instead:

- **`devstacks.slice`:** Docker's `cgroup-parent`, so every container shares
  `CPUQuota=400%`, `MemoryHigh=8G` and `MemoryMax=10G`. Agents and builds
  always keep at least half the cores. T3 already runs with `CPUWeight=1000`.
- **`dev-stack-idle-stop` (hourly):** stops (not removes) a Compose stack when
  nothing in its worktree changed for 6 hours and no real work runs there. A
  parked `claude` or `codex` session and its stdio MCP servers don't count as
  work. Cupboard's `dev` runs `docker compose up`, which starts the stack again.

Follow-up in Cupboard, outside this repo: a smaller ClickHouse dev config
(fewer background pool threads, less logging), so an idle stack uses close to
0% CPU.

### 4. Logins

The cutover and `rebuild-os.sh` keep the home directory, so logins carry over.
Only a fresh start needs them; the steps are in `README.md`, all with device
codes.

### 5. Backups (later)

A nightly restic run to Wasabi for `~/.t3/userdata`, `~/.claude`, `~/.codex`
and `git bundle`s of unpushed branches. It is not needed for the cutover, which
copies the home directory directly. restic is already installed.

### 6. Cutover from the current VM

1. Done: `create-vm.sh` built VM 1112 (`frank-workstation-next`, 10.1.11.31)
   next to the old one with 8 GiB RAM, so both fit on `pve1a`.
2. Frank checks the new VM over SSH.
3. Frank runs `prepare-cutover.sh` on the old VM, then `~/workstation/cutover.sh` on the new VM from a plain SSH
   terminal (about 15 minutes, the only time you can't work). It stops T3 on
   the old VM, copies the home directory (not toolchains or caches) and the
   NetBird identity, powers off the old VM, reruns `setup.sh`, then moves the
   new VM to 10.1.11.30, `frank-workstation` and 24 GiB, and restarts it.
4. The NetBird IP stays 100.107.41.153, because the peer key moves with it.
5. Keep the old VM (1111) stopped for 2 weeks as a rollback, then delete it.
   To roll back, stop VM 1112 before starting 1111: after cutover both use
   10.1.11.30 and the same NetBird peer.

Not copied: Docker containers and volumes. Dev stacks start empty.

### 7. Keeping it replaceable

- Rebuild the OS disk each quarter, and after each Ubuntu point release, with
  `rebuild-os.sh`. A rebuild path that is never used goes stale.
- Any change made by hand on the box must land in `workstation/` within the
  same week. The quarterly rebuild finds anything that was missed.

## Cluster facts (checked over SSH on 2026-11-30)

| Node | Threads | RAM used / total | Runs |
| --- | --- | --- | --- |
| pve1a | 20 | 51 / 63 GiB | frank-workstation (1111, 8 vCPU, 24 GiB, `fast-pool`), use1-master-01, use1-worker-01, use1-wings-01 |
| pve1c | 4 | 9 / 12 GiB | use1-master-03 |
| pve1d | 20 | 50 / 63 GiB | use1-master-02, use1-worker-02, use1-worker-03, ve-runner-01 (10 vCPU, 16 GiB) |

`pve1b` is not in the cluster membership: 3 of 4 votes, still quorate.
