#!/usr/bin/env bash
# App images (CI)
#   build APP    -> dist/APP/image.tar + SBOM, base image CVEs in reports/images/APP (report only)
#   publish APP  push EXACTLY scanned tar, sign + attach SBOM (cosign keyless). Tags: sha-<commit>, branch
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

action="${1:-}"
app="${2:-}"
[ -n "$app" ] && [ -f "apps/${app}/Dockerfile" ] || die "usage: $0 build|publish APP (a directory in apps/)"

REGISTRY="${REGISTRY:-ghcr.io}"
REPOSITORY="${GITHUB_REPOSITORY:-$(git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')}"
REPOSITORY="${REPOSITORY,,}"
REVISION="${GITHUB_SHA:-$(git rev-parse HEAD)}"
LOCAL_IMAGE="local-k8s-platform/${app}:build" # Never pushed
DIST="dist/${app}"
REPORT="reports/images/${app}"

build() {
  mkdir -p "$DIST" "$REPORT"
  # NO BuildKit attestations - SBOM from Trivy, signed by cosign
  local flags=()
  if docker buildx version >/dev/null 2>&1; then
    flags+=(--provenance=false --sbom=false)
  fi
  docker build "${flags[@]}" \
    --label "org.opencontainers.image.source=https://github.com/${REPOSITORY}" \
    --label "org.opencontainers.image.revision=${REVISION}" \
    --label "org.opencontainers.image.title=local-k8s-platform-${app}" \
    --tag "$LOCAL_IMAGE" "apps/${app}"
  docker save --output "${DIST}/image.tar" "$LOCAL_IMAGE"

  trivy image --quiet --input "${DIST}/image.tar" --format cyclonedx --output "${DIST}/sbom.cdx.json"

  # OS packages ONLY - app deps in mise run report
  trivy image --quiet --input "${DIST}/image.tar" --scanners vuln --pkg-types os \
    --format json --output "${REPORT}/trivy.json"
  # Security tab alerts point at Dockerfile
  trivy convert --quiet --format sarif "${REPORT}/trivy.json" |
    jq --arg uri "apps/${app}/Dockerfile" \
      '(.runs[].results[].locations[].physicalLocation.artifactLocation.uri) = $uri' >"${REPORT}/trivy.sarif"

  local vulns='[.Results[]?.Vulnerabilities[]?]' size
  size="$(docker image inspect --format '{{.Size}}' "$LOCAL_IMAGE")"
  count() { jq "${vulns} | map(select(.Severity == \"$1\")) | length" "${REPORT}/trivy.json"; }
  cat >"${REPORT}/summary.md" <<MD
### Image ${app}

| Base OS | Size | Components in SBOM | Critical | High | Medium | Low |
|---|---:|---:|---:|---:|---:|---:|
| $(jq -r '.Metadata.OS | "\(.Family) \(.Name)"' "${REPORT}/trivy.json") | $((size / 1024 / 1024)) MB | $(jq '.components | length' "${DIST}/sbom.cdx.json") | $(count CRITICAL) | $(count HIGH) | $(count MEDIUM) | $(count LOW) |
MD
  cat "${REPORT}/summary.md"
}

publish() {
  [ -f "${DIST}/image.tar" ] || die "${DIST}/image.tar not found - run: $0 build ${app}"

  local image="${REGISTRY}/${REPOSITORY}/${app}" branch ref
  branch="${GITHUB_REF_NAME:-$(git branch --show-current)}"
  # feat/x -> feat-x
  branch="$(tr -c 'A-Za-z0-9_.-' '-' <<<"$branch" | sed 's/-*$//' | cut -c1-128)"

  ref="$(crane push "${DIST}/image.tar" "${image}:sha-${REVISION:0:7}")"
  [[ "$ref" == "${image}@sha256:"* ]] || die "unexpected push result: ${ref}"
  crane tag "$ref" "$branch"

  # Signed by DIGEST - moved tag can't inherit
  cosign sign --yes "$ref"
  cosign attest --yes --type cyclonedx --predicate "${DIST}/sbom.cdx.json" "$ref"

  local identity="https://github.com/${GITHUB_WORKFLOW_REF:-${REPOSITORY}/.github/workflows/ci.yml@refs/heads/<branch>}"
  local summary
  summary="### Image ${app}

\`${ref}\`

Tags: \`sha-${REVISION:0:7}\`, \`${branch}\`. Verify signature & SBOM:

\`\`\`sh
cosign verify ${ref} \\
  --certificate-identity '${identity}' \\
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
cosign verify-attestation --type cyclonedx ${ref} \\
  --certificate-identity '${identity}' \\
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
\`\`\`
"
  printf '%s\n' "$summary"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n' "$summary" >>"$GITHUB_STEP_SUMMARY"
}

case "$action" in
  build) build ;;
  publish) publish ;;
  *) die "usage: $0 build|publish APP" ;;
esac
