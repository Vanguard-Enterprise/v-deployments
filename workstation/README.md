# Workstation

Scripts that build Frank's workstation, an Ubuntu 26.04 VM on PVE1, from
nothing. [PLAN.md](PLAN.md) explains the design.

| File | Use |
| --- | --- |
| `create-vm.sh` | Create a new workstation VM and configure it. |
| `rebuild-os.sh` | Replace the OS disk with a fresh Ubuntu image and keep the home disk. |
| `setup.sh` | Configure the machine. Idempotent: rerun it to apply changes or fix drift. |
| `prepare-cutover.sh`, `cutover.sh` | One-time move from the old Fedora workstation (VM 1111). |
| `mise.toml` | Tool versions. Bump one, then rerun `setup.sh`. |
| `files/` | Configs, scripts and systemd units that `setup.sh` installs. |

`create-vm.sh` and `rebuild-os.sh` run from any machine with root SSH access to
the Proxmox node. Settings are environment variables, with defaults at the top
of `lib.sh`.

## Common tasks

Change a tool version, package or unit: edit this folder, merge, then on the
workstation:

```bash
git -C ~/projects/v-deployments pull && ~/projects/v-deployments/workstation/setup.sh
```

Rebuild the OS (quarterly, or when something is broken). Run it from another
machine, because the workstation restarts:

```bash
VMID=1112 IP=10.1.11.30 ./rebuild-os.sh
```

The home disk, NetBird peer, LAN IP and VMID stay the same. Docker images and
volumes are on the OS disk, so dev stacks start empty.

Create a workstation from scratch (fresh start, or a second box):

```bash
VMID=1113 NAME=frank-workstation-2 IP=10.1.11.32 ./create-vm.sh
```

## Logins on a fresh machine

A rebuilt OS and the cutover keep the home directory, so no logins are needed.
On a machine with an empty home disk:

1. NetBird: create a one-time setup key through the hub, then
   `sudo netbird up --setup-key <key>`.
2. GitHub: `gh auth login` (device flow), then `ssh-keygen -t ed25519` and
   `gh ssh-key add ~/.ssh/id_ed25519.pub`.
3. Kubernetes: `kubectl --context use1-oidc get nodes` starts the device-code
   login. Copy `~/.kube/config` from the cluster docs or another machine first.
4. OpenBao: `applications/openbao/config/openbao-login.sh` in v-deployments.
5. Claude Code: `claude` and `/login`. Codex: `codex login --device-auth`.
6. T3 Code: copy the `t3` binary from another machine, run `./t3 install`, then
   `t3 up --headless` and pair your devices.
