#!/usr/bin/env bash
# End-to-end checks of the deployed environment.
#
#   test     "mise run e2e" - after "mise run deploy": the page through the ingress, the API,
#            NetworkPolicies (allowed paths work, everything else is blocked), runtime hardening, observability,
#            synthetic checks & alerts - every known bug of the apps must be detected and shown in Grafana.
#            Takes the database down for ~3 min (a bug shows only then) and brings it back.
#            Not for "mise run dev": the dev loop relaxes hardening on purpose, those checks would fail
#   deploy   CI: push dist/<app>/image.tar - the images built in this CI run - to the local registry
#            and deploy exactly them with Skaffold (no rebuild). Locally "mise run deploy" does this job.
#   diagnose pods, events & logs - CI prints them when a check fails
set -euo pipefail

NS="dev"
REGISTRY="127.0.0.1:5001" # local registry of the k3d cluster (cluster/k3d.yaml)
WEB="web.localhost:8080"
PROMETHEUS="prometheus.localhost:8080"
GRAFANA="grafana.localhost:8080"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

deploy() {
  local builds=() app ref
  for dir in apps/*/; do
    app="$(basename "$dir")"
    [ -f "dist/${app}/image.tar" ] || die "dist/${app}/image.tar not found - CI downloads it from the image job"
    # crane returns the digest computed by the registry; HTTP: the local registry has no TLS
    ref="$(crane push --insecure "dist/${app}/image.tar" "${REGISTRY}/${app}:e2e")"
    # Skaffold splits repository, tag & digest for the Helm values (skaffold.yaml)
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
check() { # check "description" command... - prints & records the result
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
note() { printf '    \033[2m%s\033[0m\n' "$*"; } # before a long wait - silence looks like a hang

# TCP connect from a pod to an IP:port. Service ClusterIPs, not names: a DNS failure must not pass for "blocked"
connect() { # connect <exec target> <ip> <port>
  kubectl -n "$NS" exec "$1" -- nc -z -w 3 "$2" "$3"
}
service_ip() { kubectl -n "$NS" get service "$1" -o jsonpath='{.spec.clusterIP}'; }

ingress_get() { # ingress_get <host:port> <path> [curl args...]
  local host="$1" path="$2"
  shift 2
  # --resolve: no reliance on how this machine resolves *.localhost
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
grafana_shows() { # dashboards open without login
  jq -e 'length > 0' >/dev/null <<<"$(ingress_get "$GRAFANA" /api/search --get --data-urlencode "query=$1")"
}
check_passes() { prometheus_query "probe_success{namespace=\"${NS}\", check=\"$1\"}" 'length > 0 and all(.value[1] == "1")'; }
alert_active() { prometheus_query "ALERTS{namespace=\"${NS}\", alertname=\"$1\"}" 'length > 0'; } # pending or firing
no_alert_active() { prometheus_query "ALERTS{namespace=\"${NS}\", alertname=~\"$1\"}" 'length == 0'; }
loki_rules() { ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/prometheus/api/v1/rules; }
log_alert_active() { # Loki ruler: pending or firing
  jq -e --arg name "$1" '[.data.groups[].rules[] | select(.name == $name and .state != "inactive")] | length > 0' \
    >/dev/null <<<"$(loki_rules)"
}
# shellcheck disable=SC2016 # $file is a jq variable
rules_healthy() { # every rule of this namespace loaded & evaluated without errors, in Prometheus and in Loki
  local filter='[.data.groups[] | select(.file | contains($file)) | .rules[]] | length > 0 and all(.health == "ok")'
  jq -e --arg file "${NS}-checks" "$filter" >/dev/null <<<"$(ingress_get "$PROMETHEUS" /api/v1/rules)" &&
    jq -e --arg file "${NS}-checks" "$filter" >/dev/null <<<"$(loki_rules)"
}
loki_query() { # loki_query <LogQL> <since, Unix ns> - through Grafana, like a person would query
  ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/loki/api/v1/query_range --get \
    --data-urlencode "query=$1" --data-urlencode "start=$2"
}
loki_has() { jq -e '.data.result | length > 0' >/dev/null <<<"$(loki_query "$@")"; }
# A failed query must not pass for "nothing found"
loki_has_none() { jq -e '.status == "success" and (.data.result | length == 0)' >/dev/null <<<"$(loki_query "$@")"; }
loki_rules_loaded() {
  # The ruler re-reads rule files every minute. A broken file is only logged - the old rules keep running
  # and report "ok", so a bad change would go unnoticed. One error shows up in any 75 s window
  loki_has_none '{namespace="monitoring", app="loki"} |= "unable to list rules"' "$(($(date +%s) - 75))000000000"
}
panels_without_data() { # titles of a dashboard's panels whose queries fail - or show nothing (logs may be empty)
  local dashboard panel body
  dashboard="$(ingress_get "$GRAFANA" "/api/dashboards/uid/$1")"
  jq -e '.dashboard.panels' >/dev/null <<<"$dashboard" || { echo "dashboard $1 not found"; return; }
  while read -r panel; do
    # The request the panel itself sends: Grafana fills in $__rate_interval, $__auto...
    body="$(jq -c '{from: "now-1h", to: "now", queries: [.targets[] | . + {intervalMs: 15000, maxDataPoints: 300}]}' \
      <<<"$panel")"
    jq -e --argjson panel "$panel" '[.results[]] | length > 0 and all(.status == 200 and .error == null)
      and ($panel.type == "logs" or all(any(.frames[]?; (.data.values // [[]])[0] | length > 0)))' >/dev/null \
      <<<"$(ingress_get "$GRAFANA" /api/ds/query -H 'Content-Type: application/json' -d "$body")" ||
      jq -r .title <<<"$panel"
  done < <(jq -c '.dashboard.panels[] | select(.targets)' <<<"$dashboard")
}
database_up() { # CloudNativePG: no hibernation annotation - the instances run; idempotent
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation- >/dev/null 2>&1 || true
}
retry() { # retry <seconds> command... - the app may still be warming up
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
runs_hardened() { # UID 10001 and a read-only root filesystem, as the chart asks
  local uid root_mount
  uid="$(kubectl -n "$NS" exec "deploy/$1" -- id -u)"
  # The mount itself, not "can I write to /": a non-root user can't write there even on a writable filesystem
  root_mount="$(kubectl -n "$NS" exec "deploy/$1" -- awk '$2 == "/" {print $4}' /proc/mounts)"
  [ "$uid" = 10001 ] && grep -qE '^ro(,|$)' <<<"$root_mount"
}

test_env() {
  kubectl -n "$NS" get deploy api web >/dev/null 2>&1 || die "applications are not deployed - run: mise run deploy"
  local api_ip web_ip db_ip checks_ip image
  api_ip="$(service_ip api)"
  web_ip="$(service_ip web)"
  db_ip="$(service_ip db-rw)"
  checks_ip="$(service_ip checks-blackbox-exporter)"

  # A pod without application labels: what an attacker gets after breaking into any other workload.
  # Uses the api image - already on the node, no third-party image.
  image="$(kubectl -n "$NS" get deploy api -o jsonpath='{.spec.template.spec.containers[0].image}')"
  kubectl -n "$NS" delete pod e2e-intruder --ignore-not-found --wait=true >/dev/null
  kubectl -n "$NS" run e2e-intruder --image="$image" --restart=Never \
    --labels=app.kubernetes.io/name=e2e-intruder --command -- sleep 600 >/dev/null
  # Never leave the database down (the outage checks below)
  trap 'kubectl -n "$NS" delete pod e2e-intruder --ignore-not-found --wait=false >/dev/null 2>&1; database_up' EXIT
  kubectl -n "$NS" wait pod/e2e-intruder --for=condition=Ready --timeout=120s >/dev/null

  echo "Application"
  check "page through the ingress shows the time from the database" retry 90 page_shows_db_time
  check "API answers with the time from the database (called from web)" api_returns_db_time

  # Every blocked target is first proven reachable from an allowed source - "blocked" can't mean "down"
  echo "Network policies"
  check "web -> api: allowed" connect deploy/web "$api_ip" 80
  check "api -> database: allowed" connect deploy/api "$db_ip" 5432
  check "web -> database: blocked" not connect deploy/web "$db_ip" 5432
  check "other pod -> api: blocked" not connect pod/e2e-intruder "$api_ip" 80
  check "other pod -> web: blocked (only through the ingress)" not connect pod/e2e-intruder "$web_ip" 80
  check "other pod -> database: blocked" not connect pod/e2e-intruder "$db_ip" 5432
  check "other pod -> database metrics: blocked (Prometheus only)" not connect pod/e2e-intruder "$db_ip" 9187
  check "other pod -> synthetic checks: blocked (Prometheus only)" not connect pod/e2e-intruder "$checks_ip" 9115

  echo "Runtime hardening"
  check "api runs as UID 10001 with a read-only root filesystem" runs_hardened api
  check "web runs as UID 10001 with a read-only root filesystem" runs_hardened web

  # Fresh cluster: Prometheus needs a moment to discover new monitors
  echo "Observability"
  check "Prometheus scrapes PostgreSQL metrics" retry 120 scrapes dev/db
  check "Prometheus scrapes ingress metrics (Traefik)" retry 60 scrapes monitoring/traefik
  check "no scrape target is down" retry 60 no_target_down
  check "Grafana opens dashboards without login" grafana_shows CloudNativePG

  # A request to a page that doesn't exist: web logs the request, and its broken error handler a stack trace
  # Only entries from now on: earlier runs must not make these pass
  local since marker
  since="$(date +%s)000000000"
  marker="e2e-$(date +%s)-${RANDOM}"
  ingress_get "$WEB" "/${marker}" >/dev/null
  check "web logs reach Loki & Grafana (Fluent Bit)" \
    retry 60 loki_has "{namespace=\"${NS}\", app=\"web\"} |= \"${marker}\"" "$since"
  check "a stack trace arrives as one entry, not one per line" \
    retry 30 loki_has "{namespace=\"${NS}\", app=\"web\"} | stream=\"stderr\" |~ \"Error\" |~ \"\\n +at \"" "$since"

  # deploy/charts/checks. Fresh cluster: Prometheus picks up new checks & rules within a minute or two
  echo "Synthetic checks & alerts"
  check "check passes: the page shows the time from the database" retry 180 check_passes web-page
  check "check passes: the API answers with the time from the database" retry 60 check_passes api-status
  check "alert rules load & evaluate without errors (Prometheus & Loki)" retry 120 rules_healthy
  check "Loki loaded every rule file (a broken one keeps old rules running)" loki_rules_loaded
  # Right after a previous run's outage the checks need a moment
  check "no availability alert (page, API, server errors)" \
    retry 60 no_alert_active 'WebPageBroken|APINotAnswering|WebServerErrors'

  # The bugs are in the apps on purpose (README) - the platform must see each of them.
  # Pending counts: the rule matches, "for" only delays the notification
  echo "Known bugs - detected"
  check "web: a missing page gets no error page (synthetic check)" retry 120 alert_active WebErrorPageBroken
  check "web: the error handler throws (logs)" retry 180 log_alert_active WebErrorHandlerThrows
  check "api: the response lacks request_uuid that web reads (synthetic check)" \
    retry 120 alert_active APIResponseLacksRequestUUID
  check "api: a new database connection per request (PostgreSQL logins)" \
    retry 180 log_alert_active APIConnectionPerRequest

  # The API's answer to a database error shows only while the database is down. Take it down for a while:
  # CloudNativePG hibernation - the pods stop, the data stays. As "mise run scenario:db-outage", with checks
  echo "Known bugs - database outage"
  local outage
  outage="$(date +%s)000000000"
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation=on --overwrite >/dev/null
  check "api: the check gets no answer (synthetic check)" retry 120 alert_active APINotAnswering
  check "web: the page doesn't load (synthetic check)" retry 120 alert_active WebPageBroken
  # The API's connection attempt times out first (TCP, ~2 min)
  note "waiting for the API's database connection attempt to time out (TCP, up to ~2 min)..."
  check "api: database errors logged instead of an answer (logs)" \
    retry 240 loki_has "{namespace=\"${NS}\", app=\"api\"} |~ \"Error (acquiring client|executing query)\"" "$outage"
  check "api: alert on the database errors (logs)" retry 60 log_alert_active APIDatabaseErrors
  database_up
  check "the apps recover by themselves once the database is back" retry 240 page_shows_db_time

  # After the outage: every bug has left its trace within the last hour
  echo "Known bugs - Grafana dashboard"
  local empty
  empty="$(panels_without_data "known-bugs-${NS}")"
  check "every panel of \"Known bugs (${NS})\" shows data" test -z "$empty"
  [ -z "$empty" ] || printf '      no data: %s\n' "${empty//$'\n'/, }"

  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '## E2E in k3d\n\n| | Check |\n|---|---|\n' >>"$GITHUB_STEP_SUMMARY"
    printf '%s\n' "${results[@]}" >>"$GITHUB_STEP_SUMMARY"
  fi
  [ "$failed" = 0 ] || die "some end-to-end checks failed"
  echo "All end-to-end checks passed."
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
