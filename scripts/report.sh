#!/usr/bin/env bash
# App report: ESLint + vulnerable deps -> reports/. Findings NEVER fail, only broken tool
set -euo pipefail

APPS=(api web)
OUT="reports"
rm -rf "$OUT"
mkdir -p "$OUT"

summary="${OUT}/summary.md"
details=""
cat >"$summary" <<'MD'
## Application report

Known bugs are reported, not fixed. Full reports: artifact `application-report`.

| App | ESLint errors | ESLint warnings | Critical | High | Medium | Low | Fix available |
|---|---:|---:|---:|---:|---:|---:|---:|
MD

for app in "${APPS[@]}"; do
  dir="${OUT}/${app}"
  mkdir -p "$dir"

  # Exit 1 = findings, 2 = ESLint broken
  (cd "apps/${app}" && npx eslint --format json --output-file "../../${dir}/eslint.json" ./src) || [ $? -eq 1 ]

  trivy fs --quiet --scanners vuln --format json --output "${dir}/trivy.json" "apps/${app}/package-lock.json"
  # SARIF paths relative to repo root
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
