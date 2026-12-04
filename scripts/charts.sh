#!/usr/bin/env bash
# Helm charts x values files - every combination that gets deployed, listed once.
#
#   lint          helm lint --strict every combination
#   render DIR    helm template every combination into DIR/<name>.yaml - what the cluster really gets
#   scan          render & scan for misconfigurations (Trivy, exceptions in .trivyignore.yaml).
#                 Scanners need rendered manifests: a chart with required values is silently skipped.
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
    # Set by Skaffold (locally) or Argo CD (production) - any value works for checks
    if [ "$chart" = "deploy/charts/app" ]; then
      args+=(--set image.repository=check --set image.tag=check)
    fi
    if [ "$chart" = "deploy/argocd" ]; then
      args+=(--set repoURL=https://github.com/check/check.git --set images.repository=ghcr.io/check/check)
    fi
    case "$action" in
      lint)
        # Every combination is checked, output only of the failed ones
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
    # --skip-check-update: checks built into the pinned Trivy version - same results locally & in CI.
    # --config-data: our settings for the checks (trusted registries)
    (cd "$out" && trivy config --quiet --skip-check-update --exit-code 1 \
      --ignorefile "${OLDPWD}/.trivyignore.yaml" --config-data "${OLDPWD}/.trivy" .)
    echo "no misconfigurations in rendered manifests"
    ;;
  *) echo "usage: $0 lint|render DIR|scan" >&2; exit 1 ;;
esac
