#!/usr/bin/env bash
# Environment check - "mise run doctor". Tells what is missing and how to fix it, for your OS.
# Exit code 1 if something blocks the local cluster, warnings don't fail.
set -uo pipefail

# Thresholds from real runs: cluster, apps & monitoring take ~2.5 GB. A VM with 3.3 GB RAM & 2 CPUs ran it,
# but swapped 1 GB - Kubernetes stalled, Grafana missed its health checks and operators restarted.
# Kubernetes evicts pods (disk-pressure) at ~90% disk usage
MIN_RAM_GB=4
REC_RAM_GB=6          # room for logs (Loki) & builds next to the cluster
MAX_SWAP_USED_MB=256
MIN_DISK_FREE_GB=5
REC_DISK_FREE_GB=10   # images, PostgreSQL data & logs grow over time
MAX_DISK_USED_PCT=85
CLUSTER="dev-env"                 # cluster/k3d.yaml
REGISTRY="k3d-registry.localhost" # scripts/cluster.sh

failed=0
warned=0
ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; warned=1; }
fail() { printf '  \033[31m✘\033[0m %s\n' "$*"; failed=1; }
hint() { printf '      %s\n' "$@"; }

# OS id from /etc/os-release (ubuntu, debian, fedora, arch, nixos...) or "macos"
os_id() {
  if [ "$(uname -s)" = "Darwin" ]; then echo macos; return; fi
  # shellcheck disable=SC1091
  (. /etc/os-release 2>/dev/null && echo "${ID:-linux}") || echo linux
}
OS="$(os_id)"

install_engine_hint() {
  case "$OS" in
    ubuntu|debian|pop|linuxmint)
      hint "sudo apt install -y docker.io" "sudo usermod -aG docker \$USER   # then log out & back in" ;;
    fedora|rhel|centos|rocky|almalinux)
      hint "sudo dnf install -y docker-cli moby-engine && sudo systemctl enable --now docker" \
           "sudo usermod -aG docker \$USER   # then log out & back in" ;;
    arch|manjaro|endeavouros)
      hint "sudo pacman -S docker && sudo systemctl enable --now docker" \
           "sudo usermod -aG docker \$USER   # then log out & back in" ;;
    nixos)
      hint "configuration.nix: virtualisation.docker.enable = true;" \
           "                   users.users.<you>.extraGroups = [ \"docker\" ];" \
           "sudo nixos-rebuild switch, then log out & back in" ;;
    macos)
      hint "Docker Desktop, OrbStack or Colima (brew install colima docker && colima start --memory 8)" ;;
    *)
      hint "https://docs.docker.com/engine/install/" ;;
  esac
}

# Docker without buildx (Ubuntu's docker.io) falls back to the deprecated legacy builder
install_buildx_hint() {
  case "$OS" in
    ubuntu|debian|pop|linuxmint) hint "sudo apt install -y docker-buildx" ;;
    fedora|rhel|centos|rocky|almalinux) hint "sudo dnf install -y docker-buildx" ;;
    arch|manjaro|endeavouros) hint "sudo pacman -S docker-buildx" ;;
    nixos) hint "environment.systemPackages = [ pkgs.docker-buildx ];" ;;
    *) hint "https://docs.docker.com/go/buildx/" ;;
  esac
}

echo "Toolchain"
ok "mise $(mise --version 2>/dev/null | cut -d' ' -f1)"
missing="$(mise ls --current --missing 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
if [ -n "$missing" ]; then
  fail "tools not installed: $missing"
  hint "cd . (re-enter the directory) or: mise install"
else
  ok "all tools from .mise.toml installed"
fi

echo "Container engine"
if k3d runtime-info >/dev/null 2>&1; then
  ok "reachable (${DOCKER_HOST:-unix:///var/run/docker.sock})"
  if command -v docker >/dev/null && [[ "${DOCKER_HOST:-}" != *podman* ]] && ! docker buildx version >/dev/null 2>&1; then
    warn "Docker without buildx - builds use the deprecated legacy builder (slower, no BuildKit cache)"
    install_buildx_hint
  fi
elif [ -S /var/run/docker.sock ] && [ ! -w /var/run/docker.sock ]; then
  # The most common case right after installing Docker
  fail "Docker is installed, but you have no access to /var/run/docker.sock"
  if grep -qw docker <<<"$(id -nG)"; then
    hint "you are in the docker group - is the Docker service running? sudo systemctl start docker"
  elif grep -qw "$(id -un)" <<<"$(getent group docker)"; then
    hint "you were added to the docker group, but this session started before - log out & back in"
  else
    hint "sudo usermod -aG docker \$USER   # then log out & back in"
  fi
elif [ -S /var/run/docker.sock ]; then
  fail "Docker socket exists, but the engine doesn't answer"
  hint "sudo systemctl start docker"
else
  fail "no container engine found"
  install_engine_hint
fi

echo "Resources"
if [ "$OS" = "macos" ]; then
  ram_mb=$(( $(sysctl -n hw.memsize) / 1024 / 1024 ))
else
  ram_mb=$(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) / 1024 ))
fi
ram="$(awk -v mb="$ram_mb" 'BEGIN {printf "%.1f GB", mb / 1024}')"
# MemTotal is a bit below the installed RAM - allow 0.5 GB of slack
if [ "$ram_mb" -lt $(( MIN_RAM_GB * 1024 - 512 )) ]; then
  fail "RAM: ${ram} - at least ${MIN_RAM_GB} GB needed: cluster, apps & monitoring take ~2.5 GB, plus the OS"
  hint "a VM: give it ${REC_RAM_GB} GB in the hypervisor settings"
elif [ "$ram_mb" -lt $(( REC_RAM_GB * 1024 - 512 )) ]; then
  warn "RAM: ${ram} - works, but tight; ${REC_RAM_GB} GB recommended (logs, image builds)"
else
  ok "RAM: ${ram}"
fi

# Swap in use = memory ran out at some point. Kubernetes doesn't cope well: everything slows down,
# health checks time out, pods restart. Pages stay in swap until used, so this also catches past pressure
if [ "$OS" != "macos" ]; then
  swap_used_mb="$(awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {print int((t - f) / 1024)}' /proc/meminfo)"
  if [ "$swap_used_mb" -ge "$MAX_SWAP_USED_MB" ]; then
    warn "swap in use: ${swap_used_mb} MB - memory ran out at some point: Kubernetes stalls, pods restart"
    hint "more RAM for the machine, or fewer programs next to the cluster"
  fi
fi

# Images, k3s & PostgreSQL live under the engine's data directory - usually on the root filesystem
disk_path="/"
[ -d /var/lib/docker ] && disk_path=/var/lib/docker
[ -d "${HOME}/.local/share/containers" ] && [[ "${DOCKER_HOST:-}" == *podman* ]] && disk_path="${HOME}/.local/share/containers"
free_gb=$(( $(df -Pk "$disk_path" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
used_pct=$(df -Pk "$disk_path" | awk 'NR==2 {gsub("%",""); print $5}')
disk_hints() {
  hint "see what takes space: docker system df; remove unused images & build cache: docker system prune"
  if [ "$OS" = "ubuntu" ] && command -v vgs >/dev/null; then
    hint "Ubuntu Server gives the root volume half of the disk by default - check: sudo vgs" \
         "if VFree > 0: sudo lvextend -r -l +100%FREE /dev/ubuntu-vg/ubuntu-lv   # online, no data loss"
  fi
}
if [ "$free_gb" -lt "$MIN_DISK_FREE_GB" ] || [ "$used_pct" -ge "$MAX_DISK_USED_PCT" ]; then
  fail "disk ($disk_path): ${free_gb} GB free, ${used_pct}% used - Kubernetes evicts pods at ~90%"
  disk_hints
elif [ "$free_gb" -lt "$REC_DISK_FREE_GB" ]; then
  warn "disk ($disk_path): ${free_gb} GB free - ${REC_DISK_FREE_GB} GB recommended, images & data grow"
  disk_hints
else
  ok "disk ($disk_path): ${free_gb} GB free, ${used_pct}% used"
fi

echo "Ports"
cluster_running=0
grep -qE "$CLUSTER +1/1" <<<"$(k3d cluster list "$CLUSTER" 2>/dev/null)" && cluster_running=1
# The registry keeps running after "mise run stop" - its port is ours, not a conflict
registry_running=0
grep -q running <<<"$(k3d registry list "$REGISTRY" 2>/dev/null)" && registry_running=1
# port:purpose:is our own container running
for entry in "8080:ingress:$cluster_running" "6550:Kubernetes API:$cluster_running" "5001:image registry:$registry_running"; do
  IFS=: read -r port purpose ours <<<"$entry"
  if ! (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
    ok "${port} (${purpose}) free"
  elif [ "$ours" = 1 ]; then
    ok "${port} (${purpose}) - used by ${CLUSTER}"
  else
    fail "${port} (${purpose}) is taken by another program"
    if [ "$OS" = "macos" ]; then hint "find it: lsof -nP -iTCP:${port} -sTCP:LISTEN"
    else hint "find it: ss -ltnp 'sport = :${port}'"; fi
  fi
done

echo "Cluster"
if [ "$cluster_running" = 1 ]; then
  ok "'$CLUSTER' is running"
  # readyReplicas, not condition=Available: a Deployment scaled to 0 is "Available" with no pods
  ready="$(kubectl -n cnpg-system get deployment cnpg-cloudnative-pg -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  if [ "${ready:-0}" -ge 1 ]; then
    ok "CloudNativePG operator ready"
  else
    fail "CloudNativePG operator is not ready"
    hint "machine or cluster just started? pods need a minute - run doctor again" \
         "otherwise: mise run up   # re-installs the platform"
  fi
else
  warn "'$CLUSTER' is not running - mise run up"
fi

echo
if [ "$failed" = 1 ]; then
  printf '\033[31mSome checks failed - fix them first (see hints above).\033[0m\n'
  exit 1
fi
if [ "$warned" = 1 ]; then
  printf '\033[32mAll good\033[0m - see recommendations (!) above.\n'
else
  printf '\033[32mAll good.\033[0m\n'
fi
