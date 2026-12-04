#!/usr/bin/env bash
# Alert rules (deploy/charts/checks/rules, deploy/argocd/rules), validated the way the servers read them - before a deploy.
#   Prometheus: PromQL & alert templates (promtool)
#   Loki:       LogQL (lokitool). Loki itself only logs a broken rule file and keeps running the old rules
# Tool versions match the servers in the cluster (.mise.toml).
set -euo pipefail

RULES="deploy/charts/checks/rules"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The files hold a namespace placeholder (templates/rules.yaml) - any namespace works for a syntax check
for file in prometheus loki; do
  sed 's/__NAMESPACE__/lint/g' "${RULES}/${file}.yaml" >"${tmp}/${file}.yaml"
done

promtool check rules "${tmp}/prometheus.yaml" deploy/argocd/rules/prometheus.yaml
# --dry-run: report only - without it lokitool rewrites the file, formatted
lokitool rules lint --dry-run "${tmp}/loki.yaml"
