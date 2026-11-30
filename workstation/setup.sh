#!/usr/bin/env bash
# Configure an Ubuntu 26.04 machine as Frank's workstation.
#
# Run as frank (with passwordless sudo) from this directory:
#   ./setup.sh
#
# It is idempotent: rerunning it is how drift is fixed and how tool versions in
# mise.toml are applied. It installs no credentials; see README.md for logins.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
files="$here/files"
user=$(id -un)

[[ "$user" != root ]] || { echo "Run as the workstation user, not root." >&2; exit 1; }
# shellcheck source=/dev/null
. /etc/os-release
[[ "$ID" == ubuntu ]] || { echo "Expected Ubuntu, found $ID." >&2; exit 1; }

# Containers used to test this script have no systemd; skip unit management there.
have_systemd() { [[ -d /run/systemd/system ]]; }

step() { printf '\n== %s\n' "$*"; }

# Copy a file only when it differs. Prints the path when it changed.
put() { # put [sudo] <mode> <src> <dest>
  local sudo=()
  [[ "$1" == sudo ]] && { sudo=(sudo); shift; }
  local mode=$1 src=$2 dest=$3
  if ! "${sudo[@]}" cmp -s "$src" "$dest" 2>/dev/null; then
    "${sudo[@]}" install -D -m "$mode" "$src" "$dest"
    echo "$dest"
  fi
}

# apt without prompts. sudo drops the environment, so pass the frontend here.
# apt-get fails at once while another apt run (apt-daily or unattended-upgrades
# on a fresh boot) holds a lock. DPkg::Lock::Timeout makes installs wait for the
# dpkg lock, but not "update" for the lists lock, so update retries instead.
apt() { sudo DEBIAN_FRONTEND=noninteractive apt-get -qq -o DPkg::Lock::Timeout=300 "$@"; }
apt_update() {
  local err
  for _ in $(seq 30); do
    err=$(apt update 2>&1) && return 0
    grep -q 'Could not get lock' <<<"$err" || { printf '%s\n' "$err" >&2; return 1; }
    sleep 10
  done
  printf '%s\n' "$err" >&2
  return 1
}

step "Base packages"
apt_update
apt install -y \
  build-essential pkg-config libssl-dev git curl wget ca-certificates gnupg \
  jq ripgrep fzf tmux htop tree unzip zip rsync bc file lsof \
  dnsutils iputils-ping traceroute mtr-tiny tcpdump nmap whois \
  shellcheck vim-tiny nano less man-db bash-completion \
  qemu-guest-agent systemd-zram-generator unattended-upgrades \
  restic >/dev/null

step "Docker"
if [[ ! -f /etc/apt/sources.list.d/docker.sources ]]; then
  sudo install -d -m 0755 /etc/apt/keyrings
  sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $VERSION_CODENAME
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt_update
fi
apt install -y docker-ce docker-ce-cli containerd.io \
  docker-buildx-plugin docker-compose-plugin >/dev/null
sudo usermod -aG docker "$user"
put sudo 0644 "$files/systemd-system/devstacks.slice" /etc/systemd/system/devstacks.slice
docker_changed=$(put sudo 0644 "$files/etc/docker-daemon.json" /etc/docker/daemon.json)

step "NetBird"
if [[ ! -f /etc/apt/sources.list.d/netbird.list ]]; then
  curl -fsSL https://pkgs.netbird.io/debian/public.key |
    sudo gpg --dearmor --yes -o /usr/share/keyrings/netbird-archive-keyring.gpg
  echo 'deb [signed-by=/usr/share/keyrings/netbird-archive-keyring.gpg] https://pkgs.netbird.io/debian stable main' |
    sudo tee /etc/apt/sources.list.d/netbird.list >/dev/null
  apt_update
fi
apt install -y netbird >/dev/null

step "System settings"
journald_changed=$(put sudo 0644 "$files/etc/journald-size.conf" /etc/systemd/journald.conf.d/size.conf)
if have_systemd; then
  sudo systemctl daemon-reload
  sudo systemctl enable --now docker qemu-guest-agent >/dev/null
  [[ -n "$docker_changed" ]] && sudo systemctl restart docker
  [[ -n "$journald_changed" ]] && sudo systemctl restart systemd-journald
  # User services (T3, timers) run without anyone logged in.
  sudo loginctl enable-linger "$user"
fi

step "mise and tools"
mkdir -p "$HOME/.local/bin"
[[ -x "$HOME/.local/bin/mise" ]] || curl -fsSL https://mise.run | MISE_QUIET=1 sh
mise="$HOME/.local/bin/mise"
put 0644 "$here/mise.toml" "$HOME/.config/mise/config.toml" >/dev/null
"$mise" trust -q "$HOME/.config/mise/config.toml"
"$mise" install -q
"$mise" prune -q -y || true
shims="$HOME/.local/share/mise/shims"
# kubectl finds the OIDC plugin by this name.
ln -sfn "$("$mise" which kubelogin)" "$HOME/.local/bin/kubectl-oidc_login"

step "Rust"
# Run a noisy command quietly, but show its output when it fails.
quiet() {
  local out
  out=$("$@" 2>&1) || { printf '%s\n' "$out" >&2; return 1; }
}

if [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
  quiet bash -o pipefail -c 'curl -fsSL https://sh.rustup.rs | sh -s -- -y -q --profile default --no-modify-path'
fi
quiet "$HOME/.cargo/bin/rustup" update --no-self-update stable
put 0644 "$files/etc/cargo-config.toml" "$HOME/.cargo/config.toml" >/dev/null
put 0644 "$files/etc/sccache-config" "$HOME/.config/sccache/config" >/dev/null

step "Claude Code"
[[ -x "$HOME/.local/bin/claude" ]] || curl -fsSL https://claude.ai/install.sh | bash -s >/dev/null

step "Shell"
# Services (T3 and the agents it starts) get PATH from environment.d, login
# shells from ~/.profile, and interactive shells also activate mise.
env_changed=$(put 0644 "$files/environment.d/999-workstation-path.conf" \
  "$HOME/.config/environment.d/999-workstation-path.conf")
marker="# workstation setup.sh"
if ! grep -qF "$marker" "$HOME/.profile" 2>/dev/null; then
  cat >>"$HOME/.profile" <<'EOF2'

# workstation setup.sh
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/.local/share/mise/shims:$PATH"
EOF2
fi
if ! grep -qF "$marker" "$HOME/.bashrc" 2>/dev/null; then
  cat >>"$HOME/.bashrc" <<'EOF2'

# workstation setup.sh
eval "$("$HOME/.local/bin/mise" activate bash)"
EOF2
fi

step "Scripts and user units"
for f in "$files"/bin/*; do
  put 0755 "$f" "$HOME/.local/bin/$(basename "$f")"
done
for f in "$files"/systemd-user/*; do
  put 0644 "$f" "$HOME/.config/systemd/user/$(basename "$f")"
done
dropins_changed=""
for f in "$files"/systemd-user-dropins/*/*; do
  dropins_changed+=$(put 0644 "$f" "$HOME/.config/systemd/user/${f#"$files"/systemd-user-dropins/}")
done

step "Agent skill sources"
skills="$HOME/.local/share/claude-skill-sources"
declare -A skill_repos=(
  [tstack]=https://github.com/t3dotgg/tstack
  [transitions.dev]=https://github.com/Jakubantalik/transitions.dev
)
for name in "${!skill_repos[@]}"; do
  [[ -d "$skills/$name/.git" ]] || git clone -q --depth 1 "${skill_repos[$name]}" "$skills/$name"
done

user_units=0
if have_systemd && [[ -S "/run/user/$(id -u)/bus" ]]; then
  user_units=1
  # The Fedora workstation ran these Node one-liner proxies; the sockets
  # replace them. They arrive with the home directory at cutover.
  for old in t3-lan-proxy.service t3-netbird-proxy.service; do
    if [[ -f "$HOME/.config/systemd/user/$old" ]]; then
      systemctl --user disable --now "$old" >/dev/null 2>&1 || true
      rm -f "$HOME/.config/systemd/user/$old"
      echo "removed $old"
    fi
  done
  # The user manager reads environment.d only when it starts.
  [[ -n "$env_changed" ]] && systemctl --user daemon-reexec
  systemctl --user daemon-reload
  systemctl --user enable --now \
    dev-disk-cleanup.timer dev-stack-idle-stop.timer claude-skill-sources.timer >/dev/null
  if ! systemctl --user enable --now t3-proxy-lan.socket t3-proxy-netbird.socket >/dev/null; then
    echo "A T3 proxy socket did not start. Something else holds port 3773, usually" >&2
    echo "T3 itself bound to 0.0.0.0 without its loopback-host.conf drop-in. Run:" >&2
    echo "  systemctl --user restart t3code.service" >&2
    echo "  systemctl --user restart t3-proxy-lan.socket t3-proxy-netbird.socket" >&2
    exit 1
  fi
fi

step "T3 Code"
if [[ -x "$HOME/.local/bin/t3" ]]; then
  echo "t3 is installed ($("$HOME/.local/bin/t3" --version 2>/dev/null || echo unknown version))"
  if ((user_units)) && [[ -f "$HOME/.config/systemd/user/t3code.service" ]]; then
    systemctl --user daemon-reload
    systemctl --user enable --now t3code.service >/dev/null
    # Not restarted here: this script may be running inside a T3 agent.
    if [[ -n "$dropins_changed" ]] && systemctl --user is-active --quiet t3code.service; then
      echo "T3's settings changed. Apply them with: systemctl --user restart t3code.service"
    fi
  fi
else
  echo "t3 is not installed. It comes over with the home directory at cutover;"
  echo "on a fresh machine see README.md."
fi

step "Done"
echo "Tools on PATH through $shims. Log out and back in for the docker group."
