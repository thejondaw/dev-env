#!/usr/bin/env bash
# Container images of the applications - built & published by CI (.github/workflows/ci.yml). Needs Docker.
#
#   build APP     production stage of apps/APP/Dockerfile (the same image "mise run deploy" runs)
#                 -> dist/APP/image.tar, SBOM dist/APP/sbom.cdx.json,
#                    base image vulnerabilities reports/images/APP/ (report only, never fails)
#   publish APP   push dist/APP/image.tar - exactly the scanned image, no rebuild - to the registry (crane),
#                 sign it & attach the SBOM with cosign (keyless in CI: GitHub OIDC identity, no keys to leak).
#                 Registry login first: crane auth login (CI does it).
#
# Tags: sha-<commit> (immutable) and the branch name (moves). Deploy by digest, not by tag.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

action="${1:-}"
app="${2:-}"
[ -n "$app" ] && [ -f "apps/${app}/Dockerfile" ] || die "usage: $0 build|publish APP (a directory in apps/)"

REGISTRY="${REGISTRY:-ghcr.io}"
# owner/repo, lowercase - registries accept lowercase names only
REPOSITORY="${GITHUB_REPOSITORY:-$(git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')}"
REPOSITORY="${REPOSITORY,,}"
REVISION="${GITHUB_SHA:-$(git rev-parse HEAD)}"
LOCAL_IMAGE="dev-env/${app}:build" # name inside the tarball only, never pushed
DIST="dist/${app}"
REPORT="reports/images/${app}"

build() {
  mkdir -p "$DIST" "$REPORT"
  # Plain single-platform image: the SBOM comes from Trivy and is signed by cosign.
  # BuildKit (buildx) would attach its own attestations - turn them off; the legacy builder has none
  # (Ubuntu's docker.io comes without buildx: the flags don't exist there).
  local flags=()
  if docker buildx version >/dev/null 2>&1; then
    flags+=(--provenance=false --sbom=false)
  fi
  # The source label links the GHCR package to this repository
  docker build "${flags[@]}" \
    --label "org.opencontainers.image.source=https://github.com/${REPOSITORY}" \
    --label "org.opencontainers.image.revision=${REVISION}" \
    --label "org.opencontainers.image.title=dev-env-${app}" \
    --tag "$LOCAL_IMAGE" "apps/${app}"
  docker save --output "${DIST}/image.tar" "$LOCAL_IMAGE"

  trivy image --quiet --input "${DIST}/image.tar" --format cyclonedx --output "${DIST}/sbom.cdx.json"

  # Base image (OS) packages only: application dependencies are reported by "mise run report"
  trivy image --quiet --input "${DIST}/image.tar" --scanners vuln --pkg-types os \
    --format json --output "${REPORT}/trivy.json"
  # Security tab: the Dockerfile chose the base image, so alerts point at it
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
  # Tag rules: [A-Za-z0-9_.-], at most 128 characters - feat/x becomes feat-x
  branch="$(tr -c 'A-Za-z0-9_.-' '-' <<<"$branch" | sed 's/-*$//' | cut -c1-128)"

  # crane prints image@sha256:... - the digest computed by the registry, not a local guess
  ref="$(crane push "${DIST}/image.tar" "${image}:sha-${REVISION:0:7}")"
  [[ "$ref" == "${image}@sha256:"* ]] || die "unexpected push result: ${ref}"
  crane tag "$ref" "$branch"

  # Signatures & attestations are bound to the digest: a moved tag can't inherit them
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
