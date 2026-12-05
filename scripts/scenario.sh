#!/usr/bin/env bash
# Reproduce known bugs, watch Grafana "Known bugs (dev)"
#   db-outage [s]          DB down then back -> api-no-response
#   load [s] [visitors]    parallel visitors -> api-connection-per-request
set -euo pipefail
export LC_ALL=C # Decimal point in printf/awk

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
logins_by_api() { # logins_by_api <seconds> <until, Unix time>
  local query="sum(count_over_time({namespace=\"${NS}\", app=\"postgresql\"} |= \"connection authorized\""
  query+=" | json user=\"record.user_name\" | user=\"app\" [$1s]))"
  ingress_get "$GRAFANA" /api/datasources/proxy/uid/loki/loki/api/v1/query --get \
    --data-urlencode "query=${query}" --data-urlencode "time=$2" | jq -r '.data.result[0].value[1] // "0"'
}
deployed() { kubectl -n "$NS" get cluster.postgresql.cnpg.io/db deploy/api deploy/web >/dev/null 2>&1 || die "Not deployed - mise run deploy"; }
clock() { printf '%d:%02d' $(($1 / 60)) $(($1 % 60)); }

# --- db-outage ---

database_up() {
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation- >/dev/null 2>&1 || true
}
page_status() {
  local code
  code="$(ingress_get "$WEB" / --max-time 5 -o /dev/null -w '%{http_code}' || true)"
  [ "$code" != 000 ] && echo "$code" || echo "no answer (5 s)"
}
alerts_now() {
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

  echo "DB down for ${duration} s (data stays). Ctrl+C brings it back"
  kubectl -n "$NS" annotate cluster db cnpg.io/hibernation=on --overwrite >/dev/null
  start=$SECONDS
  kubectl -n "$NS" wait pod -l cnpg.io/cluster=db --for=delete --timeout=120s >/dev/null

  # Visitor opens page during outage and waits
  visitor_start=$SECONDS
  ingress_get "$WEB" / --max-time $((duration + 60)) -o /dev/null -w '%{http_code} %{time_total}' >"$visitor" &

  printf '  %-5s  %-16s  %-14s  %s\n' time page "API check" alerts
  while [ $((SECONDS - start)) -lt "$duration" ]; do
    printf '  %-5s  %-16s  %-14s  %s\n' "$(clock $((SECONDS - start)))" "$(page_status)" \
      "$(prometheus "probe_success{namespace=\"${NS}\", check=\"api-status\"}" \
        'if .[0].value[1] == "1" then "passes" elif .[0] then "fails" else "-" end')" "$(alerts_now)"
    sleep 15
  done

  echo "DB coming back..."
  database_up
  start=$SECONDS
  until [ "$(page_status)" = 200 ]; do
    [ $((SECONDS - start)) -lt 300 ] || die "Page still broken 5 min after DB is back"
    sleep 3
  done
  echo "Page works again after $((SECONDS - start)) s"
  back=$((SECONDS - visitor_start))

  wait || true
  read -r code took <"$visitor" || true
  if [ "${code:-000}" = 000 ]; then
    printf 'Visitor during outage: NO answer in %.0f s (page back after %d s) - bug api-no-response\n' \
      "${took:-0}" "$back"
  else
    printf 'Visitor during outage: %s after %.0f s\n' "$code" "$took"
  fi
}

# --- load ---

load() {
  local duration="${1:-60}" visitors="${2:-10}" results="${tmp}/results" curl_pid end requests logins throttled limit
  deployed

  echo "Load: ${visitors} visitors for ${duration} s"
  # stderr = unbuffered, nothing lost on kill
  curl -s --parallel --parallel-max "$visitors" --resolve "${WEB}:127.0.0.1" \
    -o /dev/null -w '%{stderr}%{http_code} %{time_total}\n' "http://${WEB}/?load=[1-10000000]" 2>"$results" &
  curl_pid=$!
  sleep "$duration"
  kill "$curl_pid" 2>/dev/null || true
  wait "$curl_pid" 2>/dev/null || true
  end="$(date +%s)"
  requests="$(wc -l <"$results")"
  [ "$requests" -gt 0 ] || die "No responses - page up?"

  awk -v d="$duration" '{n[$1]++} END {
    printf "Requests: %d in %d s (%.1f/s), status:", NR, d, NR / d
    for (c in n) printf " %s x%d", c, n[c]
    print ""
  }' "$results"
  sort -n -k2 "$results" | awk '{t[NR] = $2} END {
    printf "Response time: median %.2f s, 95%% within %.2f s, slowest %.2f s\n", t[int(NR * 0.5) + 1], t[int(NR * 0.95) + 1], t[NR]
  }'

  echo "Waiting for logs & metrics..."
  sleep 30
  logins="$(logins_by_api "$duration" "$end")"
  throttled="$(prometheus "sum(rate(container_cpu_cfs_throttled_periods_total{namespace=\"${NS}\", container=\"api\"}[${duration}s])) / sum(rate(container_cpu_cfs_periods_total{namespace=\"${NS}\", container=\"api\"}[${duration}s]))" \
    '.[0].value[1] // "0" | tonumber * 100 | round' "$end")"
  limit="$(kubectl -n "$NS" get deploy api -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}')"
  echo "DB logins by API: ${logins} for ${requests} views - bug api-connection-per-request"
  echo "API CPU throttled (limit ${limit:-none}): ${throttled}% of time - password hashing per connection"
}

case "${1:-}" in
  db-outage) shift; db_outage "$@" ;;
  load) shift; load "$@" ;;
  *) die "usage: $0 db-outage [seconds] | load [seconds] [visitors]" ;;
esac
