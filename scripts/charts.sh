#!/usr/bin/env bash
# Every chart x values combo that gets deployed
#   lint | render DIR | scan (trivy on RENDERED manifests - raw charts get skipped)
set -euo pipefail

# name | namespace | chart | values files
COMBINATIONS=(
  "database-local | dev  | deploy/charts/database | database.yaml local.yaml"
  "database-prod  | prod | deploy/charts/database | database.yaml prod.yaml"
  "api-local      | dev  | deploy/charts/app      | api.yaml local.yaml"
  "api-prod       | prod | deploy/charts/app      | api.yaml prod.yaml"
  "web-local      | dev  | deploy/charts/app      | web.yaml local.yaml"
  "web-prod       | prod | deploy/charts/app      | web.yaml prod.yaml"
  "web-dev-loop   | dev  | deploy/charts/app      | web.yaml local.yaml dev-loop.yaml"
  "checks-local   | dev  | deploy/charts/checks   | "
  "checks-prod    | prod | deploy/charts/checks   | prod.yaml"
  "argocd-prod    | argocd | deploy/argocd        | "
)

each() {
  local action="$1" out="${2:-}" failed=0 combination name namespace chart files args file output
  for combination in "${COMBINATIONS[@]}"; do
    IFS='|' read -r name namespace chart files <<<"$combination"
    read -r name <<<"$name"; read -r namespace <<<"$namespace"; read -r chart <<<"$chart"
    args=(--namespace "$namespace")
    for file in $files; do args+=(-f "deploy/values/${file}"); done
    # Set by Skaffold / Argo CD at deploy
    if [ "$chart" = "deploy/charts/app" ]; then
      args+=(--set image.repository=check --set image.tag=check)
    fi
    if [ "$chart" = "deploy/argocd" ]; then
      args+=(--set repoURL=https://github.com/check/check.git --set images.repository=ghcr.io/check/check)
    fi
    case "$action" in
      lint)
        if output="$(helm lint --strict "$chart" "${args[@]}" 2>&1)"; then
          echo "ok:     ${name}"
        else
          printf 'FAILED: %s\n%s\n' "$name" "$output"
          failed=1
        fi
        ;;
      render)
        helm template "$name" "$chart" "${args[@]}" >"${out}/${name}.yaml"
        ;;
    esac
  done
  return "$failed"
}

case "${1:-}" in
  lint) each lint ;;
  render)
    [ -n "${2:-}" ] || { echo "usage: $0 render DIR" >&2; exit 1; }
    mkdir -p "$2"
    each render "$2"
    ;;
  scan)
    out="$(mktemp -d)"
    trap 'rm -rf "$out"' EXIT
    each render "$out"
    # Built-in checks only - same result locally & CI
    (cd "$out" && trivy config --quiet --skip-check-update --exit-code 1 \
      --ignorefile "${OLDPWD}/.trivyignore.yaml" --config-data "${OLDPWD}/.trivy" .)
    echo "No misconfigurations"
    ;;
  *) echo "usage: $0 lint|render DIR|scan" >&2; exit 1 ;;
esac
