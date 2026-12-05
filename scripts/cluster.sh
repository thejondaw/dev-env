#!/usr/bin/env bash
# Cluster lifecycle: up | stop | down | status | ready | prod | prod-remove | urls
# Prod from another branch: PROD_REVISION=<branch> PROD_IMAGE_TAG=develop mise run prod
set -euo pipefail

CONFIG="cluster/k3d.yaml"
NAME="$(sed -n 's/^  name: //p' "$CONFIG" | head -1)"
REGISTRY="registry.localhost"
REGISTRY_PORT="5001"

# Chart versions
MONITORING_CHART_VERSION="94.4.2" # kube-prometheus-stack
LOKI_CHART_VERSION="7.7.0"
FLUENT_BIT_CHART_VERSION="0.59.0"
CNPG_CHART_VERSION="0.29.2"
ARGOCD_CHART_VERSION="10.20.4" # ONLY with prod

log() { printf '\033[36m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

preflight() {
  k3d runtime-info >/dev/null 2>&1 || die "Docker not reachable. Start Docker (mise run doctor)"
}

exists() { k3d cluster list "$NAME" >/dev/null 2>&1; }

ensure_registry() {
  k3d registry list "k3d-${REGISTRY}" >/dev/null 2>&1 && return
  log "Creating registry localhost:${REGISTRY_PORT}"
  k3d registry create "$REGISTRY" --port "127.0.0.1:${REGISTRY_PORT}" >/dev/null
}

wait_ready() {
  log "Waiting for Traefik"
  for _ in $(seq 1 60); do # k3s installs it shortly after start
    kubectl -n kube-system get deployment traefik >/dev/null 2>&1 && break
    sleep 2
  done
  kubectl -n kube-system rollout status deployment/traefik --timeout=180s
}

# install_release <release> <namespace> <chart> <repo> <version> <values>
# Skipped if chart & values unchanged - no-op upgrade still takes ~50 s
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

install_platform() {
  # Monitoring FIRST - others need its CRDs
  log "Installing monitoring"
  install_release monitoring monitoring kube-prometheus-stack https://prometheus-community.github.io/helm-charts \
    "$MONITORING_CHART_VERSION" cluster/platform/kube-prometheus-stack.yaml
  log "Installing logs"
  install_release loki monitoring loki https://grafana.github.io/helm-charts \
    "$LOKI_CHART_VERSION" cluster/platform/loki.yaml
  install_release fluent-bit monitoring fluent-bit https://fluent.github.io/helm-charts \
    "$FLUENT_BIT_CHART_VERSION" cluster/platform/fluent-bit.yaml
  log "Installing CloudNativePG"
  install_release cnpg cnpg-system cloudnative-pg https://cloudnative-pg.github.io/charts \
    "$CNPG_CHART_VERSION" cluster/platform/cloudnative-pg.yaml
}

github_repository() {
  git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##'
}

# Argo CD + root app. Root app renders deploy/argocd from Git = list of prod apps
install_prod() {
  local repository revision="${PROD_REVISION:-main}" image_tag="${PROD_IMAGE_TAG:-}"
  repository="$(github_repository)"
  log "Installing Argo CD"
  install_release argocd argocd argo-cd https://argoproj.github.io/argo-helm \
    "$ARGOCD_CHART_VERSION" cluster/platform/argo-cd.yaml
  scripts/telegram.sh apply
  log "Prod follows ${revision}"
  kubectl apply --server-side --field-manager=local-k8s-platform -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: prod
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: local-k8s-platform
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

print_urls() {
  local password
  password="$(kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
  printf 'Grafana       http://grafana.localhost:8080       admin / %s\n' "$password"
  printf 'Prometheus    http://prometheus.localhost:8080\n'
  printf 'Alertmanager  http://alertmanager.localhost:8080\n'
  printf 'Dev           http://web.localhost:8080\n'
  if password="$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null)"; then
    printf 'Argo CD       http://argocd.localhost:8080        admin / %s\n' "$(base64 -d <<<"$password")"
    printf 'Prod          http://web.prod.localhost:8080\n'
  fi
}

case "${1:-}" in
  up)
    preflight
    ensure_registry
    if exists; then
      log "Starting cluster"
      k3d cluster start "$NAME"
    else
      log "Creating cluster"
      k3d cluster create --config "$CONFIG"
    fi
    wait_ready
    install_platform
    kubectl config set-context --current --namespace=dev >/dev/null
    log "Ready"
    print_urls
    ;;
  stop)
    preflight
    exists || die "No cluster"
    k3d cluster stop "$NAME"
    ;;
  down)
    preflight
    # Registry FIRST - it blocks deletion of cluster network
    if k3d registry list "k3d-${REGISTRY}" >/dev/null 2>&1; then
      k3d registry delete "k3d-${REGISTRY}"
    fi
    if exists; then
      k3d cluster delete --config "$CONFIG"
    else
      log "No cluster"
    fi
    ;;
  ready)
    preflight
    exists || die "No cluster - mise run up"
    grep -qE "$NAME +1/1" <<<"$(k3d cluster list "$NAME")" || die "Cluster stopped - mise run up"
    # readyReplicas, NOT Available: scaled to 0 is "Available" too
    for _ in $(seq 1 30); do
      ready="$(kubectl -n cnpg-system get deployment cnpg-cloudnative-pg -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
      [ "${ready:-0}" -ge 1 ] && exit 0
      sleep 2
    done
    die "CloudNativePG not ready - mise run up"
    ;;
  prod)
    install_prod
    log "Ready. First prod sync ~2 min"
    print_urls
    ;;
  prod-remove)
    preflight
    exists || die "No cluster"
    kubectl -n argocd delete application prod --ignore-not-found --wait=true --timeout=5m
    scripts/telegram.sh remove
    log "Prod removed, Argo CD stays"
    ;;
  urls)
    preflight
    exists || die "No cluster - mise run up"
    print_urls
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
