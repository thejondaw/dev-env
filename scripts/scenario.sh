#!/usr/bin/env bash
# Reproduce known bugs that need special conditions - and watch the platform detect them.
# Live view: Grafana -> dashboard "Known bugs (dev)" (mise run grafana). Needs: mise run deploy
#
#   db-outage [seconds]         the database goes down, then comes back (default: 180 s).
#                               CloudNativePG hibernation: the pods stop, the data stays on its volume.
#                               Shows bug api-no-response: the API logs the error and never answers
#   load [seconds] [visitors]   parallel visitors on the page (default: 60 s, 10 visitors).
#                               Shows bug api-connection-per-request: a database login for every request,
#                               the API's CPU spent on password hashing
set -euo pipefail
# Decimal point in printf, sort & awk - whatever the system language
export LC_ALL=C

NS="dev"
WEB="web.localhost:8080"
PROMETHEUS="prometheus.localhost:8080"
GRAFANA="grafana.localhost:8080"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

ingress_get() { # ingress_get <host:port> <path> [curl args...]
  local host="$1" path="$2"
  shift 2
  curl -s --max-time 10 --resolve "${host}:127.0.0.1" "$@" "http://${host}${path}"
}
prometheus() { # prometheus <PromQL> <jq filter on the result list> [Unix time]
  ingress_get "$PROMETHEUS" /api/v1/query --get --data-urlencode "query=$1" \
    --data-urlencode "time=${3:-$(date +%s)}" | jq -r ".data.result | $2"
}
loki_alert_state() { # Loki ruler, through Grafana
  ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/prometheus/api/v1/rules |
    jq -r --arg name "$1" '[.data.groups[].rules[] | select(.name == $name) | .state][0] // "unknown"'
}
logins_by_api() { # logins_by_api <seconds> <until, Unix time> - PostgreSQL logs every login (log_connections)
  local query="sum(count_over_time({namespace=\"${NS}\", app=\"postgresql\"} |= \"connection authorized\""
  query+=" | json user=\"record.user_name\" | user=\"app\" [$1s]))"
  ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/loki/api/v1/query --get \
    --data-urlencode "query=${query}" --data-urlencode "time=$2" | jq -r '.data.result[0].value[1] // "0"'
}
deployed() { kubectl -n "$NS" get cluster.postgresql.cnpg.io/db deploy/api deploy/web >/dev/null 2>&1 || die "not deployed - run: mise run deploy"; }
clock() { printf '%d:%02d' $(($1 / 60)) $(($1 % 60)); }

# --- db-outage ---

database_up() {
  # No annotation - no hibernation; idempotent
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation- >/dev/null 2>&1 || true
}
page_status() {
  local code
  code="$(ingress_get "$WEB" / --max-time 5 -o /dev/null -w '%{http_code}' || true)"
  [ "$code" != 000 ] && echo "$code" || echo "no answer (5 s)"
}
alerts_now() { # alerts this scenario raises, with state
  local alerts
  alerts="$(prometheus "ALERTS{namespace=\"${NS}\", alertname=~\"APINotAnswering|WebPageBroken|WebServerErrors\"}" \
    '[.[] | "\(.metric.alertname) \(.metric.alertstate)"] | join(", ")')"
  case "$(loki_alert_state APIDatabaseErrors)" in
    firing | pending) alerts="${alerts:+${alerts}, }APIDatabaseErrors $(loki_alert_state APIDatabaseErrors)" ;;
  esac
  echo "${alerts:--}"
}

db_outage() {
  local duration="${1:-180}" start visitor="${tmp}/visitor" visitor_start back code took
  deployed
  trap 'database_up; rm -rf "$tmp"' EXIT

  echo "Database outage for ${duration} s (CloudNativePG hibernation - the data stays). Ctrl+C brings it back."
  echo "Watch: Grafana -> Known bugs (${NS}), rows api-no-response & Overview"
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation=on --overwrite >/dev/null
  start=$SECONDS
  kubectl -n "$NS" wait pod -l cnpg.io/cluster=db --for=delete --timeout=120s >/dev/null

  # A visitor opens the page once the database is gone, and waits - until a minute after the outage
  visitor_start=$SECONDS
  ingress_get "$WEB" / --max-time $((duration + 60)) -o /dev/null -w '%{http_code} %{time_total}' >"$visitor" &

  printf '  %-5s  %-16s  %-14s  %s\n' time page "API check" alerts
  while [ $((SECONDS - start)) -lt "$duration" ]; do
    printf '  %-5s  %-16s  %-14s  %s\n' "$(clock $((SECONDS - start)))" "$(page_status)" \
      "$(prometheus "probe_success{namespace=\"${NS}\", check=\"api-status\"}" \
        'if .[0].value[1] == "1" then "passes" elif .[0] then "fails" else "-" end')" "$(alerts_now)"
    sleep 15
  done

  echo "The database comes back..."
  database_up
  start=$SECONDS
  until [ "$(page_status)" = 200 ]; do
    [ $((SECONDS - start)) -lt 300 ] || die "the page still fails 5 min after the database came back"
    sleep 3
  done
  echo "The page works again $((SECONDS - start)) s later - no restart needed."
  back=$((SECONDS - visitor_start))

  wait || true
  read -r code took <"$visitor" || true
  if [ "${code:-000}" = 000 ]; then
    printf 'A visitor who opened the page during the outage: no answer in %.0f s - the page worked again after %d s.\n' \
      "${took:-0}" "$back"
    echo "  The API logged the error and never answered; web waits for it without a timeout (bug api-no-response)."
  else
    printf 'A visitor who opened the page during the outage: %s after %.0f s.\n' "$code" "$took"
  fi
}

# --- load ---

load() {
  local duration="${1:-60}" visitors="${2:-10}" results="${tmp}/results" curl_pid end requests logins throttled limit
  deployed

  echo "Load: ${visitors} parallel visitors on the page for ${duration} s."
  echo "Watch: Grafana -> Known bugs (${NS}), row api-connection-per-request"
  # One line per response, to stderr: unbuffered - nothing is lost when curl is stopped.
  # The URL range is read lazily: curl runs until stopped, not to the end of the range
  curl -s --parallel --parallel-max "$visitors" --resolve "${WEB}:127.0.0.1" \
    -o /dev/null -w '%{stderr}%{http_code} %{time_total}\n' "http://${WEB}/?load=[1-10000000]" 2>"$results" &
  curl_pid=$!
  sleep "$duration"
  kill "$curl_pid" 2>/dev/null || true
  wait "$curl_pid" 2>/dev/null || true
  end="$(date +%s)"
  requests="$(wc -l <"$results")"
  [ "$requests" -gt 0 ] || die "no responses - is the page up? mise run e2e"

  awk -v d="$duration" '{n[$1]++} END {
    printf "Requests: %d in %d s (%.1f/s), status:", NR, d, NR / d
    for (c in n) printf " %s x%d", c, n[c]
    print ""
  }' "$results"
  sort -n -k2 "$results" | awk '{t[NR] = $2} END {
    printf "Response time: median %.2f s, 95%% within %.2f s, slowest %.2f s\n", t[int(NR * 0.5) + 1], t[int(NR * 0.95) + 1], t[NR]
  }'

  echo "Waiting for logs & metrics to arrive..."
  sleep 30
  logins="$(logins_by_api "$duration" "$end")"
  throttled="$(prometheus "sum(rate(container_cpu_cfs_throttled_periods_total{namespace=\"${NS}\", container=\"api\"}[${duration}s])) / sum(rate(container_cpu_cfs_periods_total{namespace=\"${NS}\", container=\"api\"}[${duration}s]))" \
    '.[0].value[1] // "0" | tonumber * 100 | round' "$end")"
  limit="$(kubectl -n "$NS" get deploy api -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}')"
  echo "Database logins by the API: ${logins} for ${requests} page views - a new connection each (bug api-connection-per-request)."
  echo "API CPU at its limit (${limit:-none}) ${throttled}% of the time: password hashing (SCRAM) for every new connection."
}

case "${1:-}" in
  db-outage) shift; db_outage "$@" ;;
  load) shift; load "$@" ;;
  *) die "usage: $0 db-outage [seconds] | load [seconds] [visitors]" ;;
esac
