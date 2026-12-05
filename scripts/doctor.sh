#!/usr/bin/env bash
# Environment check. Exit 1 = something BLOCKS the cluster
set -uo pipefail

MIN_RAM_GB=4 # Cluster + monitoring ~2.5 GB, prod +0.8 GB
REC_RAM_GB=8
MAX_SWAP_USED_MB=256
MIN_DISK_FREE_GB=5
REC_DISK_FREE_GB=10
MAX_DISK_USED_PCT=85 # Kubernetes evicts pods at ~90%
CLUSTER="local-k8s-platform"
REGISTRY="k3d-registry.localhost"

failed=0

ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✘\033[0m %s\n' "$*"; failed=1; }
hint() { printf '      %s\n' "$@"; }

macos=0
[ "$(uname -s)" = Darwin ] && macos=1

echo "Tools"
missing="$(mise ls --current --missing 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
if [ -n "$missing" ]; then
  fail "Not installed: $missing"
  hint "mise install"
else
  ok "All tools installed"
fi

echo "Docker"
if k3d runtime-info >/dev/null 2>&1; then
  ok "Reachable"
  docker buildx version >/dev/null 2>&1 || warn "No buildx - legacy builder, slower"
elif [ -S /var/run/docker.sock ] && [ ! -w /var/run/docker.sock ]; then
  fail "No access to /var/run/docker.sock"
  if grep -qw docker <<<"$(id -nG)"; then
    hint "In docker group - service running? sudo systemctl start docker"
  else
    hint "sudo usermod -aG docker \$USER, then log out & in"
  fi
elif [ -S /var/run/docker.sock ]; then
  fail "Docker not answering"
  hint "sudo systemctl start docker"
else
  if command -v docker >/dev/null; then fail "Docker CLI only, NO daemon"; else fail "Docker not installed"; fi
  hint "NixOS: virtualisation.docker.enable = true; + docker group" "Other: https://docs.docker.com/engine/install/"
fi

echo "Resources"
if [ "$macos" = 1 ]; then
  ram_mb=$(( $(sysctl -n hw.memsize) / 1024 / 1024 ))
else
  ram_mb=$(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) / 1024 ))
fi
ram="$(awk -v mb="$ram_mb" 'BEGIN {printf "%.1f GB", mb / 1024}')"
if [ "$ram_mb" -lt $(( MIN_RAM_GB * 1024 - 512 )) ]; then
  fail "RAM ${ram} - need ${MIN_RAM_GB} GB"
elif [ "$ram_mb" -lt $(( REC_RAM_GB * 1024 - 512 )) ]; then
  warn "RAM ${ram} - tight, ${REC_RAM_GB} GB recommended"
else
  ok "RAM ${ram}"
fi

# Swap used = memory ran out: Kubernetes stalls, pods restart
if [ "$macos" = 0 ]; then
  swap_used_mb="$(awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {print int((t - f) / 1024)}' /proc/meminfo)"
  [ "$swap_used_mb" -ge "$MAX_SWAP_USED_MB" ] && warn "Swap in use: ${swap_used_mb} MB - memory ran out"
fi

disk_path="/"
[ -d /var/lib/docker ] && disk_path=/var/lib/docker
free_gb=$(( $(df -Pk "$disk_path" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
used_pct=$(df -Pk "$disk_path" | awk 'NR==2 {gsub("%",""); print $5}')
if [ "$free_gb" -lt "$MIN_DISK_FREE_GB" ] || [ "$used_pct" -ge "$MAX_DISK_USED_PCT" ]; then
  fail "Disk ${disk_path}: ${free_gb} GB free, ${used_pct}% used"
  hint "docker system prune"
elif [ "$free_gb" -lt "$REC_DISK_FREE_GB" ]; then
  warn "Disk ${disk_path}: ${free_gb} GB free - ${REC_DISK_FREE_GB} GB recommended"
else
  ok "Disk ${disk_path}: ${free_gb} GB free"
fi

echo "Ports"
cluster_running=0
grep -qE "$CLUSTER +1/1" <<<"$(k3d cluster list "$CLUSTER" 2>/dev/null)" && cluster_running=1
registry_running=0 # Registry keeps running after stop - its port is ours
grep -q running <<<"$(k3d registry list "$REGISTRY" 2>/dev/null)" && registry_running=1
for entry in "8080:ingress:$cluster_running" "6550:Kubernetes API:$cluster_running" "5001:registry:$registry_running"; do
  IFS=: read -r port purpose ours <<<"$entry"
  if ! (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
    ok "${port} ${purpose} free"
  elif [ "$ours" = 1 ]; then
    ok "${port} ${purpose} - ours"
  else
    fail "${port} ${purpose} TAKEN by another program"
    hint "ss -ltnp 'sport = :${port}'"
  fi
done

echo "Cluster"
if [ "$cluster_running" = 1 ]; then
  ok "Running"
  ready="$(kubectl -n cnpg-system get deployment cnpg-cloudnative-pg -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  if [ "${ready:-0}" -ge 1 ]; then
    ok "CloudNativePG ready"
  else
    fail "CloudNativePG not ready"
    hint "Just started? Wait a minute. Else: mise run up"
  fi
else
  warn "Not running - mise run up"
fi

echo
if [ "$failed" = 1 ]; then
  printf '\033[31mFix failed checks first.\033[0m\n'
  exit 1
fi
printf '\033[32mAll good.\033[0m\n'
