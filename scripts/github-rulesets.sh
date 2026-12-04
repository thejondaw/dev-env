#!/usr/bin/env bash
# Branch protection as code - "mise run github:rulesets" applies .github/rulesets/<name>.json to the repository.
# Creates the ruleset, or updates the existing one with the same name (= file name). Idempotent.
#
# Maintainers only: needs the GitHub CLI logged in as a repository admin (gh auth login).
set -euo pipefail

command -v gh >/dev/null || { echo "ERROR: GitHub CLI (gh) is required: https://cli.github.com" >&2; exit 1; }
repo="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

for file in .github/rulesets/*.json; do
  name="$(basename "$file" .json)"
  id="$(gh api "repos/${repo}/rulesets" -q ".[] | select(.name == \"${name}\") | .id")"
  if [ -n "$id" ]; then
    gh api --method PUT "repos/${repo}/rulesets/${id}" --input "$file" >/dev/null
    echo "updated: ${name}"
  else
    gh api --method POST "repos/${repo}/rulesets" --input "$file" >/dev/null
    echo "created: ${name}"
  fi
done
