#!/usr/bin/env bash
# Apply .github/rulesets/*.json (branch protection). Needs gh as repo admin
set -euo pipefail

command -v gh >/dev/null || { echo "ERROR: Needs gh" >&2; exit 1; }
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
