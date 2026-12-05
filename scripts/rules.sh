#!/usr/bin/env bash
# Lint alert rules: promtool (PromQL), lokitool (LogQL). Loki itself SILENTLY keeps old rules
set -euo pipefail

RULES="deploy/charts/checks/rules"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

for file in prometheus loki; do
  sed 's/__NAMESPACE__/lint/g' "${RULES}/${file}.yaml" >"${tmp}/${file}.yaml"
done

promtool check rules "${tmp}/prometheus.yaml" deploy/argocd/rules/prometheus.yaml
lokitool rules lint --dry-run "${tmp}/loki.yaml"
