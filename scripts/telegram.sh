#!/usr/bin/env bash
# Telegram alerts for prod: Alertmanager sends critical alerts of namespace prod to your Telegram chat.
# The bot token & chat id live in Git encrypted (cluster/telegram/secret.enc.yaml, SOPS + age - scripts/secrets.sh).
#
#   apply    (mise run prod) decrypts them into a Secret in prod and adds the route & message
#            (cluster/telegram/alertmanager-config.yaml). No file, no age key or placeholders: Telegram stays off
#   remove   (mise run prod:remove) removes both
#   test     a test alert (mise run alerts:test): a message within ~30 s, "resolved" a few minutes later
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

NS="prod"
SECRET="cluster/telegram/secret.enc.yaml"
CONFIG="cluster/telegram/alertmanager-config.yaml"
ALERTMANAGER="alertmanager.localhost:8080"

value() { sops decrypt --extract "[\"stringData\"][\"$1\"]" "$SECRET"; }

apply() {
  local chat_id
  if [ ! -f "$SECRET" ]; then
    log "Telegram alerts: off - no ${SECRET} (mise run secrets:edit)"
    return
  fi
  if ! chat_id="$(value chat-id 2>/dev/null)"; then
    log "Telegram alerts: off - can't decrypt ${SECRET}: no matching age key at ${SOPS_AGE_KEY_FILE:-?} (README: Secrets)"
    return
  fi
  # The token is checked, never printed
  if ! [[ "$chat_id" =~ ^-?[0-9]+$ && "$(value bot-token)" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
    log "Telegram alerts: off - ${SECRET} still has placeholders (mise run secrets:edit)"
    return
  fi
  kubectl get namespace "$NS" >/dev/null 2>&1 || kubectl create namespace "$NS" >/dev/null
  # Decrypted straight into the cluster - never written to disk. A chat id typed without quotes is a number:
  # stringData takes strings only
  sops decrypt --output-type json "$SECRET" | jq '.stringData |= map_values(tostring)' | kubectl apply -f - >/dev/null
  sed "s/__CHAT_ID__/${chat_id}/" "$CONFIG" | kubectl apply -f - >/dev/null
  log "Telegram alerts: on - critical alerts of ${NS} (try: mise run alerts:test)"
}

remove() {
  kubectl -n "$NS" delete alertmanagerconfig.monitoring.coreos.com/telegram secret/alertmanager-telegram \
    --ignore-not-found >/dev/null
}

test_alert() {
  kubectl -n "$NS" get alertmanagerconfig.monitoring.coreos.com/telegram >/dev/null 2>&1 ||
    die "Telegram alerts are off - mise run prod sets them up (needs ${SECRET} & your age key)"
  # Ends in 2 min: Alertmanager then sends "resolved" too
  jq -n '[{
    labels: {alertname: "TelegramTest", namespace: "prod", severity: "critical"},
    annotations: {
      summary: "Test from mise run alerts:test - Telegram alerts work",
      description: "Not a real problem. Resolves by itself in 2 min"
    },
    endsAt: (now + 120 | todate)
  }]' | curl -sf --max-time 10 --resolve "${ALERTMANAGER}:127.0.0.1" -H 'Content-Type: application/json' \
    --data @- "http://${ALERTMANAGER}/api/v2/alerts" >/dev/null || die "Alertmanager didn't accept the alert"
  log "Sent: TelegramTest - a message within ~30 s, \"resolved\" a few minutes later"
  log "Nothing? Alertmanager's log: kubectl -n monitoring logs alertmanager-monitoring-kube-prometheus-alertmanager-0"
}

case "${1:-}" in
  apply) apply ;;
  remove) remove ;;
  test) test_alert ;;
  *) die "usage: $0 apply | remove | test" ;;
esac
