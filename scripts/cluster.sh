#!/usr/bin/env bash
# Local cluster lifecycle - called by mise tasks (mise run up / stop / down / status)
#
#   up      create the cluster from cluster/k3d.yaml, or start it if it exists
#   stop    stop containers, keep data (fast "up" next time)
#   down    delete the cluster & image registry - all data is lost
#   status  show cluster, nodes & system pods
#   ready   check the cluster & platform before a deploy (used by mise run deploy / dev)
set -euo pipefail

CONFIG="cluster/k3d.yaml"
NAME="$(sed -n 's/^  name: //p' "$CONFIG" | head -1)"
REGISTRY="registry.localhost" # container: k3d-registry.localhost
REGISTRY_PORT="5001"
APP_NAMESPACE="dev" # where Skaffold deploys the applications (skaffold.yaml)

# Platform components installed into every cluster (stage 7: managed by Argo CD instead)
CNPG_CHART_VERSION="0.29.2" # operator 1.30.2

log() { printf '\033[36m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# Fail early with a clear message instead of a k3d stack of errors
preflight() {
  if ! k3d runtime-info >/dev/null 2>&1; then
    die "container engine is not reachable (DOCKER_HOST=${DOCKER_HOST:-unset}).
  Docker:          start Docker
  rootless Podman: systemctl --user enable --now podman.socket
Then re-enter the directory (cd .) so mise picks up the engine. Details: mise run doctor"
  fi
}

exists() { k3d cluster list "$NAME" >/dev/null 2>&1; }

# Registry is created here, not in cluster/k3d.yaml: k3d attaches it to the "bridge" network,
# which exists in Docker only - Podman calls its default network "podman"
ensure_registry() {
  if k3d registry list "k3d-${REGISTRY}" >/dev/null 2>&1; then
    return
  fi
  # Default network of the engine: "bridge" in Docker, "podman" in Podman
  local network="bridge"
  [[ "${DOCKER_HOST:-}" == *podman* ]] && network="podman"
  log "Creating image registry localhost:${REGISTRY_PORT}"
  # stdout: progress & a usage tutorial - noise here. Errors go to stderr and stay visible
  k3d registry create "$REGISTRY" --port "127.0.0.1:${REGISTRY_PORT}" --default-network "$network" >/dev/null
}

wait_ready() {
  log "Waiting for ingress (Traefik)"
  # Traefik is installed by k3s itself shortly after start - wait for the deployment to appear first
  for _ in $(seq 1 60); do
    kubectl -n kube-system get deployment traefik >/dev/null 2>&1 && break
    sleep 2
  done
  kubectl -n kube-system rollout status deployment/traefik --timeout=180s
}

# Platform: operators the applications rely on. "upgrade --install" - safe to run on every "up"
install_platform() {
  log "Installing platform: CloudNativePG operator"
  helm upgrade --install cnpg cloudnative-pg \
    --repo https://cloudnative-pg.github.io/charts --version "$CNPG_CHART_VERSION" \
    --namespace cnpg-system --create-namespace \
    --values cluster/platform/cloudnative-pg.yaml \
    --wait --timeout 5m >/dev/null
}

case "${1:-}" in
  up)
    preflight
    ensure_registry
    if exists; then
      log "Starting existing cluster '$NAME'"
      k3d cluster start "$NAME"
    else
      log "Creating cluster '$NAME' from $CONFIG"
      k3d cluster create --config "$CONFIG"
    fi
    wait_ready
    install_platform
    # kubectl in this directory looks at the applications by default (project-local kubeconfig only)
    kubectl config set-context --current --namespace="$APP_NAMESPACE" >/dev/null
    log "Ready: kubectl get nodes | ingress http://localhost:8080 | registry localhost:5001"
    ;;
  stop)
    preflight
    exists || die "cluster '$NAME' does not exist"
    k3d cluster stop "$NAME"
    ;;
  down)
    preflight
    # Registry first: while attached, it blocks deletion of the cluster network
    if k3d registry list "k3d-${REGISTRY}" >/dev/null 2>&1; then
      k3d registry delete "k3d-${REGISTRY}"
    fi
    if exists; then
      k3d cluster delete --config "$CONFIG"
    else
      log "Cluster '$NAME' does not exist - nothing to delete"
    fi
    ;;
  ready)
    preflight
    exists || die "cluster '$NAME' does not exist - run: mise run up"
    grep -qE "$NAME +1/1" <<<"$(k3d cluster list "$NAME")" || die "cluster '$NAME' is stopped - run: mise run up"
    # A missing or evicted operator fails the deploy with a cryptic webhook error - say it plainly.
    # readyReplicas, not condition=Available: a Deployment scaled to 0 is "Available" with no pods.
    for _ in $(seq 1 30); do
      ready="$(kubectl -n cnpg-system get deployment cnpg-cloudnative-pg -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
      [ "${ready:-0}" -ge 1 ] && exit 0
      sleep 2
    done
    die "CloudNativePG operator is not ready - run: mise run up (details: mise run doctor)"
    ;;
  status)
    preflight
    k3d cluster list
    exists || exit 0
    kubectl get nodes -o wide
    kubectl get pods -n kube-system
    ;;
  *)
    die "usage: $0 up|stop|down|status|ready"
    ;;
esac
