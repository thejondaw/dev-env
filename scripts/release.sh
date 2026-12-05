#!/usr/bin/env bash
# Releases. Version = tag on main. fix -> patch, feat -> minor, ! -> major
#   preview  next version & notes if develop merged into main
#   open     same + open/update PR develop -> main (needs gh)
#   publish  CI on main: tag, image tags X.Y.Z, GitHub Release. Re-run safe
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

SEMVER='^v[0-9]+\.[0-9]+\.[0-9]+$'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Empty if nothing to release
next_version() {
  local version
  version="$(cog bump --auto --dry-run 2>"${tmp}/cog.err")" || die "cog: $(cat "${tmp}/cog.err")"
  if [[ "$version" =~ $SEMVER ]]; then echo "$version"; fi
}

release_notes() {
  cog changelog --at "$1" | cat -s | sed '/./,$!d'
}

# Merge develop into main in throwaway repo, like CI will. Sets $version, ${tmp}/notes.md
preview() {
  local repo="${tmp}/repo"
  git fetch --quiet --tags origin main develop
  [ "$(git rev-list --count origin/main..origin/develop)" -gt 0 ] || die "Nothing to release"

  git init --quiet --initial-branch=preview "$repo"
  git -C "$repo" fetch --quiet "$PWD" \
    "+refs/remotes/origin/main:refs/heads/main" "+refs/remotes/origin/develop:refs/heads/develop" "+refs/tags/*:refs/tags/*"
  git -C "$repo" config user.name "release preview"
  git -C "$repo" config user.email "release-preview@localhost"
  git -C "$repo" config core.hooksPath /dev/null
  git -C "$repo" switch --quiet main
  git -C "$repo" merge --quiet --no-ff --no-edit develop >/dev/null ||
    die "develop conflicts with main - merge main into develop first"

  cd "$repo"
  version="$(next_version)"
  [ -n "$version" ] || die "No fix/feat since last release"
  cog bump --auto >/dev/null 2>&1 # Local tag, changelog needs it
  release_notes "$version" >"${tmp}/notes.md"
  cd - >/dev/null
}

show() {
  printf 'Next version: %s\n\n' "$version"
  cat "${tmp}/notes.md"
}

open_pr() {
  local title number
  command -v gh >/dev/null || die "Needs gh"
  preview
  show
  title="chore(release): ${version}"
  cat - "${tmp}/notes.md" >"${tmp}/body.md" <<EOF
Merge with **merge commit**. CI tags \`${version}\`, Argo CD deploys to prod.
New commits on develop? \`mise run release\` again.

EOF
  number="$(gh pr list --base main --head develop --state open --json number --jq '.[0].number // empty')"
  if [ -n "$number" ]; then
    gh pr edit "$number" --title "$title" --body-file "${tmp}/body.md" >/dev/null
    echo "Updated: $(gh pr view "$number" --json url --jq .url)"
  else
    gh pr create --base main --head develop --title "$title" --body-file "${tmp}/body.md"
  fi
}

publish() {
  local sha version previous image app
  sha="$(git rev-parse HEAD)"
  # Already tagged = re-run
  version="$(git tag --points-at HEAD --list 'v*' | grep -E "$SEMVER" | sort -V | tail -1 || true)"
  if [ -z "$version" ]; then
    version="$(next_version)"
    if [ -z "$version" ]; then
      echo "No fix/feat since last release"
      return
    fi
    cog bump --auto >/dev/null # Local only, GitHub creates tag with release
  fi
  echo "Release ${version} (${sha:0:7})"

  # Same digest = signature stays valid
  image="ghcr.io/${GITHUB_REPOSITORY,,}"
  for app in apps/*/Dockerfile; do
    app="$(basename "$(dirname "$app")")"
    crane tag "${image}/${app}:sha-${sha:0:7}" "${version#v}"
    echo "  image ${image}/${app}:${version#v}"
  done

  if gh release view "$version" >/dev/null 2>&1; then
    echo "  Release ${version} exists"
    return
  fi
  release_notes "$version" >"${tmp}/notes.md"
  if previous="$(git describe --tags --abbrev=0 --match 'v*' "${sha}^" 2>/dev/null)"; then
    printf '\n**All changes**: %s/compare/%s...%s\n' \
      "${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}" "$previous" "$version" >>"${tmp}/notes.md"
  fi
  gh release create "$version" --target "$sha" --title "$version" --notes-file "${tmp}/notes.md"
}

case "${1:-}" in
  preview) preview && show ;;
  open) open_pr ;;
  publish) publish ;;
  *) die "usage: $0 preview | open | publish" ;;
esac
