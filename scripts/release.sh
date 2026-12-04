#!/usr/bin/env bash
# Releases. A version is a tag on main (cog.toml); the commits since the last release decide it -
# Conventional Commits -> SemVer: fix -> patch, feat -> minor, "!" / BREAKING CHANGE -> major (minor while 0.x).
#
#   preview   (mise run release:preview) the version & release notes that merging develop into main would get
#   open      (mise run release) the same, then opens - or updates - the pull request develop -> main.
#             Needs the GitHub CLI logged in (gh auth login)
#   publish   (CI, every push to main - .github/workflows/ci.yml) tags the commit with the version, adds the version
#             to its images (ghcr.io/...:X.Y.Z - the images CI built & signed from this very commit) and publishes
#             the GitHub Release. A re-run finishes what's missing. Only chore, docs, ... since the last release:
#             no new version
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

SEMVER='^v[0-9]+\.[0-9]+\.[0-9]+$'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Run in a checkout of main. Prints the next version, nothing if no commit asks for one
next_version() {
  local version
  version="$(cog bump --auto --dry-run 2>"${tmp}/cog.err")" || die "cog: $(cat "${tmp}/cog.err")"
  if [[ "$version" =~ $SEMVER ]]; then echo "$version"; fi
}

# Release notes of a version that is tagged (cog changelog: .github/release-notes.tera)
release_notes() {
  cog changelog --at "$1" | cat -s | sed '/./,$!d' # no blank lines at the start, single ones between
}

# Release notes for what develop would bring into main - computed the way CI will: main with develop merged in,
# in a throwaway repository. Sets "version", writes the notes to ${tmp}/notes.md
preview() {
  local repo="${tmp}/repo"
  git fetch --quiet --tags origin main develop
  [ "$(git rev-list --count origin/main..origin/develop)" -gt 0 ] || die "nothing to release: main has all of develop"

  git init --quiet --initial-branch=preview "$repo"
  git -C "$repo" fetch --quiet "$PWD" \
    "+refs/remotes/origin/main:refs/heads/main" "+refs/remotes/origin/develop:refs/heads/develop" "+refs/tags/*:refs/tags/*"
  # Repository-local identity for the throwaway merge commit; no hooks - nothing leaves this directory
  git -C "$repo" config user.name "release preview"
  git -C "$repo" config user.email "release-preview@localhost"
  git -C "$repo" config core.hooksPath /dev/null
  git -C "$repo" switch --quiet main
  git -C "$repo" merge --quiet --no-ff --no-edit develop >/dev/null ||
    die "develop doesn't merge cleanly into main - bring main's changes into develop first"

  cd "$repo"
  version="$(next_version)"
  [ -n "$version" ] || die "no fix, feat or breaking change on develop since the last release - nothing to release"
  cog bump --auto >/dev/null 2>&1 # a local tag in the throwaway repository: cog changelog needs one
  release_notes "$version" >"${tmp}/notes.md"
  cd - >/dev/null
}

show() {
  printf 'Next version: %s\n\n' "$version"
  cat "${tmp}/notes.md"
}

open_pr() {
  local title number
  command -v gh >/dev/null || die "GitHub CLI (gh) is required: https://cli.github.com"
  preview
  show
  title="chore(release): ${version}"
  cat - "${tmp}/notes.md" >"${tmp}/body.md" <<EOF
Merge with **Create a merge commit**: CI tags \`${version}\` on main, adds it to the images and publishes
the GitHub Release. Argo CD deploys main to prod once CI has published the images of the merge commit.

More commits on develop before the merge? Run \`mise run release\` again - it updates the version & notes.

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
  # Already tagged: a re-run of the job finishes what's missing
  version="$(git tag --points-at HEAD --list 'v*' | grep -E "$SEMVER" | sort -V | tail -1 || true)"
  if [ -z "$version" ]; then
    version="$(next_version)"
    if [ -z "$version" ]; then
      echo "No fix, feat or breaking change since the last release - no new version."
      return
    fi
    cog bump --auto >/dev/null # local tag only; GitHub creates it with the release below
  fi
  echo "Release ${version} (${sha:0:7})"

  # The images of this commit - published by CI before this step. Same digest: the signature stays valid
  image="ghcr.io/${GITHUB_REPOSITORY,,}"
  for app in apps/*/Dockerfile; do
    app="$(basename "$(dirname "$app")")"
    crane tag "${image}/${app}:sha-${sha:0:7}" "${version#v}"
    echo "  image ${image}/${app}:${version#v}"
  done

  if gh release view "$version" >/dev/null 2>&1; then
    echo "  GitHub Release ${version} exists already"
    return
  fi
  release_notes "$version" >"${tmp}/notes.md"
  # The previous release: first parent of a merge commit is main before the merge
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
