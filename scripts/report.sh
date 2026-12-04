#!/usr/bin/env bash
# Application report - "mise run report".
# The applications have known bugs on purpose: they are NOT fixed here, they are detected & logged.
# Findings never fail the run - only a broken tool does.
#
#   reports/<app>/eslint.json   code problems (ESLint with the app's own rules)
#   reports/<app>/trivy.json    vulnerable dependencies (Trivy, package-lock.json)
#   reports/<app>/trivy.sarif   the same for the GitHub Security tab (uploaded by CI)
#   reports/summary.md          summary (CI: job summary)
set -euo pipefail

APPS=(api web)
OUT="reports"
rm -rf "$OUT"
mkdir -p "$OUT"

summary="${OUT}/summary.md"
details=""
cat >"$summary" <<'MD'
## Application report

Known bugs are detected & logged, not fixed. Full reports: `reports/` (CI: artifact `application-report`).

| App | ESLint errors | ESLint warnings | Critical | High | Medium | Low | Fix available |
|---|---:|---:|---:|---:|---:|---:|---:|
MD

for app in "${APPS[@]}"; do
  dir="${OUT}/${app}"
  mkdir -p "$dir"

  # ESLint exits 1 when it finds problems - that is the report. Exit 2 means ESLint itself failed.
  (cd "apps/${app}" && npx eslint --format json --output-file "../../${dir}/eslint.json" ./src) || [ $? -eq 1 ]

  trivy fs --quiet --scanners vuln --format json --output "${dir}/trivy.json" "apps/${app}/package-lock.json"
  # SARIF paths must be relative to the repository root - Trivy writes them relative to the scanned file
  trivy convert --quiet --format sarif "${dir}/trivy.json" |
    jq --arg prefix "apps/${app}/" \
      '(.runs[].results[].locations[].physicalLocation.artifactLocation.uri) |= ($prefix + .)' \
      >"${dir}/trivy.sarif"

  vulns='[.Results[]?.Vulnerabilities[]?]'
  count() { jq "${vulns} | map(select(.Severity == \"$1\")) | length" "${dir}/trivy.json"; }
  printf '| %s | %s | %s | %s | %s | %s | %s | %s |\n' "$app" \
    "$(jq '[.[].errorCount] | add // 0' "${dir}/eslint.json")" \
    "$(jq '[.[].warningCount] | add // 0' "${dir}/eslint.json")" \
    "$(count CRITICAL)" "$(count HIGH)" "$(count MEDIUM)" "$(count LOW)" \
    "$(jq "${vulns} | map(select((.FixedVersion // \"\") != \"\")) | length" "${dir}/trivy.json")" >>"$summary"

  # Collapsible details: most frequent ESLint rules, critical & high vulnerabilities
  details+="
<details><summary><b>${app}</b>: ESLint rules & critical/high vulnerabilities</summary>

| ESLint rule | Count |
|---|---:|
$(jq -r '[.[].messages[].ruleId // "parse error"] | group_by(.) | map({rule: .[0], n: length})
         | sort_by(-.n) | .[:10][] | "| `\(.rule)` | \(.n) |"' "${dir}/eslint.json")

| Severity | Vulnerability | Package | Installed | Fixed in |
|---|---|---|---|---|
$(jq -r "${vulns} | map(select(.Severity == \"CRITICAL\" or .Severity == \"HIGH\"))
         | sort_by(.Severity != \"CRITICAL\", .PkgName)[]
         | \"| \(.Severity) | \(if .PrimaryURL then \"[\(.VulnerabilityID)](\(.PrimaryURL))\" else .VulnerabilityID end) | \(.PkgName) | \(.InstalledVersion) | \(.FixedVersion // \"-\") |\"" \
  "${dir}/trivy.json")

</details>
"
done

printf '%s' "$details" >>"$summary"
cat "$summary"
