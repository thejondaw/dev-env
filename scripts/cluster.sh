#!/usr/bin/env bash
# Local cluster lifecycle - called by mise tasks (mise run up / stop / down / status)
#
#   up      create the cluster from cluster/k3d.yaml, or start it if it exists
#   stop    stop containers, keep data (fast "up" next time)
#   down    delete the cluster & image registry - all data is lost
#   status  show cluster, nodes & system pods
#   ready   check the cluster & platform before a deploy (used by mise run deploy / dev)
#   prod    Argo CD + namespace "prod" that follows the branch main (deploy/argocd). Try another branch:
#           PROD_REVISION=<branch> PROD_IMAGE_TAG=<image tag, e.g. develop> mise run prod
#           Telegram alerts too, if cluster/telegram/secret.enc.yaml can be decrypted (scripts/telegram.sh)
#   prod-remove  delete namespace prod's applications & Telegram alerts, keep Argo CD
#   urls    addresses of the web UIs and their admin passwords
set -euo pipefail

CONFIG="cluster/k3d.yaml"
NAME="$(sed -n 's/^  name: //p' "$CONFIG" | head -1)"
REGISTRY="registry.localhost" # container: k3d-registry.localhost
REGISTRY_PORT="5001"
APP_NAMESPACE="dev" # where Skaffold deploys the applications (skaffold.yaml)

# Platform components installed into every cluster by "up"; Argo CD by "prod" - it deploys the apps, not the platform
MONITORING_CHART_VERSION="94.4.2" # kube-prometheus-stack: Prometheus Operator 0.95.2, Grafana 13.3.2
LOKI_CHART_VERSION="7.7.0"        # Loki 3.6
FLUENT_BIT_CHART_VERSION="0.59.0" # Fluent Bit 5.2.1
CNPG_CHART_VERSION="0.29.2"       # operator 1.30.2
ARGOCD_CHART_VERSION="10.20.4"    # Argo CD 3.6.4 - installed by "prod" only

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

# install_release <release> <namespace> <chart> <repo> <version> <values file>
# "upgrade --install" - safe on every "up". Skipped when the chart version & values haven't changed since
# the last successful install: a no-op upgrade of the monitoring stack still takes ~50 s
install_release() {
  local release="$1" namespace="$2" chart="$3" repo="$4" version="$5" values="$6" config
  config="$( (echo "$chart $version"; cat "$values") | sha256sum | cut -c1-16)"
  if [ -n "$(helm list --namespace "$namespace" --selector "name=${release},status=deployed,config=${config}" -q)" ]; then
    log "  ${release}: up to date"
    return
  fi
  helm upgrade --install "$release" "$chart" --repo "$repo" --version "$version" \
    --namespace "$namespace" --create-namespace --values "$values" \
    --labels "config=${config}" --wait --timeout 10m >/dev/null
}

# Platform: what the applications rely on
install_platform() {
  # First: other components ship monitors & dashboards that need its resource types (CRDs)
  log "Installing platform: metrics & alerts (Prometheus, Alertmanager, Grafana)"
  install_release monitoring monitoring kube-prometheus-stack https://prometheus-community.github.io/helm-charts \
    "$MONITORING_CHART_VERSION" cluster/platform/kube-prometheus-stack.yaml
  log "Installing platform: logs (Loki, Fluent Bit)"
  install_release loki monitoring loki https://grafana.github.io/helm-charts \
    "$LOKI_CHART_VERSION" cluster/platform/loki.yaml
  install_release fluent-bit monitoring fluent-bit https://fluent.github.io/helm-charts \
    "$FLUENT_BIT_CHART_VERSION" cluster/platform/fluent-bit.yaml
  log "Installing platform: CloudNativePG operator"
  install_release cnpg cnpg-system cloudnative-pg https://cloudnative-pg.github.io/charts \
    "$CNPG_CHART_VERSION" cluster/platform/cloudnative-pg.yaml
}

# This repository on GitHub - Argo CD reads it over HTTPS (public, no credentials)
github_repository() {
  git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##'
}

# Production: Argo CD, then the root Application - it renders deploy/argocd from Git, and that chart
# lists the applications of prod. From then on Argo CD keeps prod equal to the branch (checks every minute)
install_prod() {
  local repository revision="${PROD_REVISION:-main}" image_tag="${PROD_IMAGE_TAG:-}"
  repository="$(github_repository)"
  log "Installing GitOps: Argo CD"
  install_release argocd argocd argo-cd https://argoproj.github.io/argo-helm \
    "$ARGOCD_CHART_VERSION" cluster/platform/argo-cd.yaml
  scripts/telegram.sh apply
  log "Production: namespace prod follows ${revision} of github.com/${repository}"
  kubectl apply --server-side --field-manager=dev-env -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: prod
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: dev-env
  # Deleting it deletes the applications of prod, and they - what they deployed
  finalizers:
    - resources-finalizer.argocd.argoproj.io/foreground
spec:
  project: default
  source:
    repoURL: https://github.com/${repository}.git
    targetRevision: ${revision}
    path: deploy/argocd
    helm:
      parameters:
        - name: repoURL
          value: https://github.com/${repository}.git
        - name: targetRevision
          value: ${revision}
        - name: images.repository
          value: ghcr.io/${repository,,}
$([ -z "$image_tag" ] || printf '        - name: images.tag\n          value: "%s"\n' "$image_tag")
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
EOF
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
    log "Ready: kubectl get nodes | ingress http://localhost:8080 | registry localhost:5001 | Grafana: mise run grafana"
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
  prod)
    install_prod
    log "Ready: Argo CD http://argocd.localhost:8080 (password: mise run grafana) | prod http://web.prod.localhost:8080"
    log "First sync takes a few minutes: images from GHCR, 3 PostgreSQL instances one after another"
    ;;
  prod-remove)
    preflight
    exists || die "cluster '$NAME' does not exist"
    # The finalizers delete everything prod's applications deployed, databases included
    kubectl -n argocd delete application prod --ignore-not-found --wait=true --timeout=5m
    scripts/telegram.sh remove
    log "Production removed. Argo CD stays: mise run prod brings prod back"
    ;;
  urls)
    preflight
    exists || die "cluster '$NAME' does not exist - run: mise run up"
    password="$(kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
    printf 'Grafana       http://grafana.localhost:8080   dashboards without login; to save & change: admin / %s\n' "$password"
    printf 'Prometheus    http://prometheus.localhost:8080   targets, queries, alert rules\n'
    printf 'Alertmanager  http://alertmanager.localhost:8080   firing alerts, silences\n'
    # Argo CD: only after "mise run prod". The chart generates the admin password into this Secret
    if password="$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null)"; then
      printf 'Argo CD       http://argocd.localhost:8080   prod applications without login; to sync & change: admin / %s\n' \
        "$(base64 -d <<<"$password")"
      printf 'Production    http://web.prod.localhost:8080\n'
    fi
    ;;
  status)
    preflight
    k3d cluster list
    exists || exit 0
    kubectl get nodes -o wide
    kubectl get pods -n kube-system
    ;;
  *)
    die "usage: $0 up|stop|down|status|ready|prod|prod-remove|urls"
    ;;
esac
