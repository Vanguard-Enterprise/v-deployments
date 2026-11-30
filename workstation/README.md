# Workstation boxes

Scripts that spin up Ubuntu 26.04 dev boxes on PVE1. Each box gets a fun name,
an address on the locked-down Workstations VLAN, the full dev setup, and joins
NetBird by itself. [PLAN.md](PLAN.md) explains the design.

| File | Use |
| --- | --- |
| `create-vm.sh [name]` | Spin up a new box. Without a name, it picks a free one from `FUN_NAMES` in `lib.sh`. |
| `rebuild-os.sh <name>` | Replace a box's OS disk with a fresh Ubuntu image, keeping its home disk and NetBird peer. |
| `destroy-vm.sh <name>` | Delete a box and both its disks. |
| `setup.sh` | Configures a box. Idempotent: rerun it on a box to apply changes or fix drift. |
| `mise.toml` | Tool versions. Bump one, then rerun `setup.sh`. |
| `files/` | Configs, scripts and systemd units that `setup.sh` installs. |

The VM scripts run from any machine with root SSH access to the Proxmox node
(`pve1a` by default). Settings are environment variables with defaults at the
top of `lib.sh`; for example `CORES=8 MEMORY_MIB=16384 ./create-vm.sh`.

## What a new box gets

- **Size:** 4 cores, 8 GiB RAM, a 60 GiB OS disk and a 100 GiB home disk on
  `fast-pool`. `create-vm.sh` refuses to start a box that would leave the node
  with less than 4 GiB free.
- **Network:** VLAN 12 (Workstations, 10.1.12.0/24) with an address from DHCP.
  You reach it over NetBird: `ssh frank@<name>.intra.vngenterprise.com`.
- **NetBird:** joins with the reusable setup key "Workstation boxes
  (auto-join)", which puts it in the `Workstation_Access` group. The key lives
  only on `pve1a` in `/root/workstation/netbird-setup-key` (root, mode 600)
  and expires 2027-11-30.
- **Logins:** none are copied. Run `gh auth login`, `claude` and so on once on
  the box.

## Workstations VLAN (UniFi)

Network "Workstations", VLAN 12, 10.1.12.0/24, DHCP .10 to .250, in its own
firewall zone "Workstations". Everything is blocked by default; these
policies allow:

| Policy | From | To |
| --- | --- | --- |
| Workstations 01-04 | Workstations | Gateway: DHCP, DNS (UDP and TCP), NTP only |
| Workstations 99 | Workstations | Gateway: everything else blocked |
| Workstations 10 | Workstations | pve (VLAN 40): TCP 22 and 8006 |
| Workstations 11 | Workstations | DMZ - Production (k8s, VLAN 50): TCP 6443, 50000, 50001, 443, 80 |
| Workstations 12 | Workstations | Workstations: TCP 22, so one box can set up another |

The internet is allowed. Nothing on any other VLAN can open a connection to a
box; reach boxes over NetBird.

Notes:

- **Return traffic:** policies 10 to 12 need "allow return traffic". Without
  it, replies from Proxmox and k8s are dropped, because inbound to
  Workstations is blocked.
- **Same-subnet traffic:** boxes share one subnet, so traffic between them
  stays on the switch and never reaches the firewall. Policy 12 only matters
  if that changes.
- **Switch ports:** UniFi added the new network to the exclusion list of the
  "Datacenter" switch port profile (the Proxmox host ports). It was removed from
  that list, so the nodes carry VLAN 12.
- **Recovery when locked out:** a box can't reach the UniFi console on the
  gateway. Use the cloud connector (`cloud.py raw ...
  /v1/connector/consoles/<host id>/proxy/network/...`) or the UniFi app.

## Browser for agents

Boxes have no desktop. Agents drive headless Chrome: `setup.sh` installs the
libraries and fonts it needs, and `create-vm.sh` copies `t3` from the machine
that runs it, then `setup.sh` runs `t3 install` and `t3 browser setup`.
