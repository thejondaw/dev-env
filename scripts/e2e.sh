#!/usr/bin/env bash
# End-to-end checks of namespace dev
#   test      after mise run deploy (NOT dev - dev loop relaxes hardening). Takes DB down ~3 min
#   deploy    push CI-built dist/<app>/image.tar, deploy EXACTLY them
#   diagnose  pods, events, logs (CI on failure)
set -euo pipefail

NS="dev"
REGISTRY="127.0.0.1:5001"
WEB="web.localhost:8080"
PROMETHEUS="prometheus.localhost:8080"
GRAFANA="grafana.localhost:8080"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

deploy() {
  local builds=() app ref
  for dir in apps/*/; do
    app="$(basename "$dir")"
    [ -f "dist/${app}/image.tar" ] || die "No dist/${app}/image.tar"
    ref="$(crane push --insecure "dist/${app}/image.tar" "${REGISTRY}/${app}:e2e")"
    builds+=("{\"imageName\":\"${app}\",\"tag\":\"${REGISTRY}/${app}:e2e@${ref#*@}\"}")
  done
  mkdir -p dist
  printf '{"builds":[%s]}\n' "$(IFS=,; echo "${builds[*]}")" >dist/e2e-artifacts.json
  cat dist/e2e-artifacts.json
  skaffold deploy --build-artifacts dist/e2e-artifacts.json
}

# --- test ---

results=()
failed=0
check() { # check "name" command...
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    printf '  \033[32m✔\033[0m %s\n' "$name"
    results+=("| ✔ | ${name} |")
  else
    printf '  \033[31m✘\033[0m %s\n' "$name"
    results+=("| ✘ | ${name} |")
    failed=1
  fi
}
not() { ! "$@"; }
note() { printf '    \033[2m%s\033[0m\n' "$*"; }

# By IP, NOT name - DNS failure must not pass for "blocked"
connect() { # connect <exec target> <ip> <port>
  kubectl -n "$NS" exec "$1" -- nc -z -w 3 "$2" "$3"
}
service_ip() { kubectl -n "$NS" get service "$1" -o jsonpath='{.spec.clusterIP}'; }

ingress_get() { # ingress_get <host:port> <path> [curl args...]
  local host="$1" path="$2"
  shift 2
  curl -s --max-time 5 --resolve "${host}:127.0.0.1" "$@" "http://${host}${path}"
}
page_shows_db_time() {
  grep -qE "Welcome, it's [0-9]{4}-[0-9]{2}-[0-9]{2}T" <<<"$(ingress_get "$WEB" /)"
}
prometheus_query() { # prometheus_query <PromQL> <jq condition on the result list>
  jq -e ".data.result | $2" >/dev/null \
    <<<"$(ingress_get "$PROMETHEUS" /api/v1/query --get --data-urlencode "query=$1")"
}
scrapes() { prometheus_query "up{job=\"$1\"}" 'length > 0 and all(.value[1] == "1")'; }
no_target_down() { prometheus_query 'up == 0' 'length == 0'; }
grafana_shows() {
  jq -e 'length > 0' >/dev/null <<<"$(ingress_get "$GRAFANA" /api/search --get --data-urlencode "query=$1")"
}
check_passes() { prometheus_query "probe_success{namespace=\"${NS}\", check=\"$1\"}" 'length > 0 and all(.value[1] == "1")'; }
alert_active() { prometheus_query "ALERTS{namespace=\"${NS}\", alertname=\"$1\"}" 'length > 0'; } # Pending or firing
no_alert_active() { prometheus_query "ALERTS{namespace=\"${NS}\", alertname=~\"$1\"}" 'length == 0'; }
loki_rules() { ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/prometheus/api/v1/rules; }
log_alert_active() {
  jq -e --arg name "$1" '[.data.groups[].rules[] | select(.name == $name and .state != "inactive")] | length > 0' \
    >/dev/null <<<"$(loki_rules)"
}
# shellcheck disable=SC2016 # $file is a jq variable
rules_healthy() { # Prometheus & Loki
  local filter='[.data.groups[] | select(.file | contains($file)) | .rules[]] | length > 0 and all(.health == "ok")'
  jq -e --arg file "${NS}-checks" "$filter" >/dev/null <<<"$(ingress_get "$PROMETHEUS" /api/v1/rules)" &&
    jq -e --arg file "${NS}-checks" "$filter" >/dev/null <<<"$(loki_rules)"
}
loki_query() { # loki_query <LogQL> <since, ns>
  ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/loki/api/v1/query_range --get \
    --data-urlencode "query=$1" --data-urlencode "start=$2"
}
loki_has() { jq -e '.data.result | length > 0' >/dev/null <<<"$(loki_query "$@")"; }
# Failed query must NOT pass for "nothing found"
loki_has_none() { jq -e '.status == "success" and (.data.result | length == 0)' >/dev/null <<<"$(loki_query "$@")"; }
loki_rules_loaded() {
  # Broken rule file is ONLY logged, old rules keep running
  loki_has_none '{namespace="monitoring", app="loki"} |= "unable to list rules"' "$(($(date +%s) - 75))000000000"
}
panels_without_data() { # Titles of failing/empty panels
  local dashboard panel body
  dashboard="$(ingress_get "$GRAFANA" "/api/dashboards/uid/$1")"
  jq -e '.dashboard.panels' >/dev/null <<<"$dashboard" || { echo "dashboard $1 not found"; return; }
  while read -r panel; do
    body="$(jq -c '{from: "now-1h", to: "now", queries: [.targets[] | . + {intervalMs: 15000, maxDataPoints: 300}]}' \
      <<<"$panel")"
    jq -e --argjson panel "$panel" '[.results[]] | length > 0 and all(.status == 200 and .error == null)
      and ($panel.type == "logs" or all(any(.frames[]?; (.data.values // [[]])[0] | length > 0)))' >/dev/null \
      <<<"$(ingress_get "$GRAFANA" /api/ds/query -H 'Content-Type: application/json' -d "$body")" ||
      jq -r .title <<<"$panel"
  done < <(jq -c '.dashboard.panels[] | select(.targets)' <<<"$dashboard")
}
database_up() {
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation- >/dev/null 2>&1 || true
}
retry() { # retry <seconds> command...
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}
api_returns_db_time() {
  grep -q '"time"' <<<"$(kubectl -n "$NS" exec deploy/web -- wget -qO- -T 5 "http://$(service_ip api)/api/status")"
}
# shellcheck disable=SC2016 # the awk program is expanded by awk inside the container
runs_hardened() { # UID 10001 + read-only root mount
  local uid root_mount
  uid="$(kubectl -n "$NS" exec "deploy/$1" -- id -u)"
  root_mount="$(kubectl -n "$NS" exec "deploy/$1" -- awk '$2 == "/" {print $4}' /proc/mounts)"
  [ "$uid" = 10001 ] && grep -qE '^ro(,|$)' <<<"$root_mount"
}

test_env() {
  kubectl -n "$NS" get deploy api web >/dev/null 2>&1 || die "Not deployed - mise run deploy"
  local api_ip web_ip db_ip checks_ip image
  api_ip="$(service_ip api)"
  web_ip="$(service_ip web)"
  db_ip="$(service_ip db-rw)"
  checks_ip="$(service_ip checks-blackbox-exporter)"

  # Pod without app labels = attacker in another workload
  image="$(kubectl -n "$NS" get deploy api -o jsonpath='{.spec.template.spec.containers[0].image}')"
  kubectl -n "$NS" delete pod e2e-intruder --ignore-not-found --wait=true >/dev/null
  kubectl -n "$NS" run e2e-intruder --image="$image" --restart=Never \
    --labels=app.kubernetes.io/name=e2e-intruder --command -- sleep 600 >/dev/null
  trap 'kubectl -n "$NS" delete pod e2e-intruder --ignore-not-found --wait=false >/dev/null 2>&1; database_up' EXIT
  kubectl -n "$NS" wait pod/e2e-intruder --for=condition=Ready --timeout=120s >/dev/null

  echo "App"
  check "Page shows time from DB" retry 90 page_shows_db_time
  check "API answers with DB time" api_returns_db_time

  # Blocked targets first proven reachable - "blocked" can't mean "down"
  echo "Network policies"
  check "web -> api: allowed" connect deploy/web "$api_ip" 80
  check "api -> db: allowed" connect deploy/api "$db_ip" 5432
  check "web -> db: BLOCKED" not connect deploy/web "$db_ip" 5432
  check "other pod -> api: BLOCKED" not connect pod/e2e-intruder "$api_ip" 80
  check "other pod -> web: BLOCKED (ingress only)" not connect pod/e2e-intruder "$web_ip" 80
  check "other pod -> db: BLOCKED" not connect pod/e2e-intruder "$db_ip" 5432
  check "other pod -> db metrics: BLOCKED" not connect pod/e2e-intruder "$db_ip" 9187
  check "other pod -> checks: BLOCKED" not connect pod/e2e-intruder "$checks_ip" 9115

  echo "Hardening"
  check "api: UID 10001, read-only root" runs_hardened api
  check "web: UID 10001, read-only root" runs_hardened web

  echo "Observability"
  check "PostgreSQL metrics scraped" retry 120 scrapes dev/db
  check "Traefik metrics scraped" retry 60 scrapes monitoring/traefik
  check "No target down" retry 60 no_target_down
  check "Grafana without login" grafana_shows "Kubernetes / Views / Global"

  # Missing page: web logs request + stack trace. ONLY new entries count
  local since marker
  since="$(date +%s)000000000"
  marker="e2e-$(date +%s)-${RANDOM}"
  ingress_get "$WEB" "/${marker}" >/dev/null
  check "Logs reach Loki" \
    retry 60 loki_has "{namespace=\"${NS}\", app=\"web\"} |= \"${marker}\"" "$since"
  check "Stack trace = one entry" \
    retry 30 loki_has "{namespace=\"${NS}\", app=\"web\"} | stream=\"stderr\" |~ \"Error\" |~ \"\\n +at \"" "$since"

  echo "Checks & alerts"
  check "Check passes: page" retry 180 check_passes web-page
  check "Check passes: API" retry 60 check_passes api-status
  check "Alert rules healthy" retry 120 rules_healthy
  check "Loki loaded all rule files" loki_rules_loaded
  check "No availability alert" \
    retry 60 no_alert_active 'WebPageBroken|APINotAnswering|WebServerErrors'

  # Bugs are there ON PURPOSE - each must be detected. Pending counts
  echo "Known bugs"
  check "web: no error page" retry 120 alert_active WebErrorPageBroken
  check "web: error handler throws" retry 180 log_alert_active WebErrorHandlerThrows
  check "api: no request_uuid" retry 120 alert_active APIResponseLacksRequestUUID
  check "api: DB connection per request" retry 180 log_alert_active APIConnectionPerRequest

  # DB down (hibernation, data stays) - one bug shows ONLY then
  echo "Known bugs - DB outage"
  local outage
  outage="$(date +%s)000000000"
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation=on --overwrite >/dev/null
  check "api: no answer" retry 120 alert_active APINotAnswering
  check "web: page doesn't load" retry 120 alert_active WebPageBroken
  note "Waiting for API's DB connect timeout (up to ~2 min)..."
  check "api: DB errors logged, no answer" \
    retry 240 loki_has "{namespace=\"${NS}\", app=\"api\"} |~ \"Error (acquiring client|executing query)\"" "$outage"
  check "api: DB error alert" retry 60 log_alert_active APIDatabaseErrors
  database_up
  check "Apps recover after DB is back" retry 240 page_shows_db_time

  echo "Known bugs dashboard"
  local empty
  empty="$(panels_without_data "known-bugs-${NS}")"
  check "Every panel has data" test -z "$empty"
  [ -z "$empty" ] || printf '      No data: %s\n' "${empty//$'\n'/, }"

  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '## E2E in k3d\n\n| | Check |\n|---|---|\n' >>"$GITHUB_STEP_SUMMARY"
    printf '%s\n' "${results[@]}" >>"$GITHUB_STEP_SUMMARY"
  fi
  [ "$failed" = 0 ] || die "E2E failed"
  echo "All passed."
}

diagnose() {
  set +e
  kubectl -n "$NS" get all,networkpolicy,cluster.postgresql.cnpg.io -o wide
  kubectl -n "$NS" get events --sort-by=.lastTimestamp | tail -30
  for app in api web; do
    echo "--- logs: ${app}"
    kubectl -n "$NS" logs "deploy/${app}" --tail=50 --all-containers
  done
}

case "${1:-}" in
  deploy) deploy ;;
  test) test_env ;;
  diagnose) diagnose ;;
  *) die "usage: $0 test|deploy|diagnose" ;;
esac
