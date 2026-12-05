#!/usr/bin/env bash
# Telegram alerts for prod. Token & chat id in Git ENCRYPTED (SOPS + age): cluster/telegram/secret.enc.yaml
#   setup   ask token, find chat id, encrypt (mise run telegram)
#   apply   decrypt into cluster (mise run prod). No file/key = Telegram off
#   remove  delete from cluster
#   test    send test alert through Alertmanager
#   check   every *.enc.yaml really encrypted (lint, git hook)
set -euo pipefail

NS="prod"
SECRET="cluster/telegram/secret.enc.yaml"
CONFIG="cluster/telegram/alertmanager-config.yaml"
ALERTMANAGER="alertmanager.localhost:8080"
API="${TELEGRAM_API:-https://api.telegram.org}"
KEY="${SOPS_AGE_KEY_FILE:?run through mise}"

log() { printf '\033[36m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# tg <method> [curl args...]. Token via stdin config - NEVER in argv
tg() {
  local method="$1"
  shift
  curl -sS --max-time 30 -K - "$@" <<<"url = \"${API}/bot${token}/${method}\""
}

# --- setup ---

ensure_key() {
  [ -f "$KEY" ] && return
  mkdir -p "$(dirname "$KEY")"
  chmod 700 "$(dirname "$KEY")"
  age-keygen -pq=false -o "$KEY" 2>/dev/null # Classic key: short public part
  log "Created age key ${KEY} - BACK IT UP, never commit"
}

# .sops.yaml must encrypt for YOUR key
ensure_recipient() {
  local public
  public="$(age-keygen -y "$KEY")"
  if [ ! -f .sops.yaml ]; then
    cat >.sops.yaml <<EOF
# Who can decrypt *.enc.yaml. Public keys ONLY
creation_rules:
  - path_regex: \.enc\.yaml$
    encrypted_regex: ^(data|stringData)$ # Values only, names stay readable
    age: ${public}
stores:
  yaml:
    indent: 2
EOF
  elif ! grep -q "$public" .sops.yaml; then
    sed -i -E "s/^( *age:).*/\1 ${public}/" .sops.yaml
    log ".sops.yaml now encrypts for YOUR key"
  fi
}

find_chat() { # find_chat <wait s>. Latest chat that wrote to bot
  tg getUpdates --get --data "timeout=$1" |
    jq -r '[.result[] | (.message // .my_chat_member // .channel_post).chat | select(.)] | last
           | select(.) | "\(.id) \(.title // .first_name // .username)"'
}

setup() {
  local bot chat chat_id name
  ensure_key
  ensure_recipient

  read -rsp "Bot token from @BotFather: " token
  echo
  [[ "$token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || die "Doesn't look like a token (123456:ABC...)"
  bot="$(tg getMe | jq -r '.result.username // empty')"
  [ -n "$bot" ] || die "Telegram rejected token"
  log "Bot @${bot}"

  chat="$(find_chat 0)"
  if [ -z "$chat" ]; then
    log "Open https://t.me/${bot}, press START or send any message. Waiting..."
    for _ in 1 2 3 4 5 6; do
      chat="$(find_chat 20)"
      [ -n "$chat" ] && break
    done
  fi
  if [ -n "$chat" ]; then
    read -r chat_id name <<<"$chat"
    log "Chat: ${name} (${chat_id})"
  else
    read -rp "Not found. Chat id: " chat_id
  fi
  [[ "$chat_id" =~ ^-?[0-9]+$ ]] || die "Chat id must be a number"

  tg sendMessage --data-urlencode "chat_id=${chat_id}" \
    --data-urlencode "text=✅ local-k8s-platform: Telegram alerts connected" | jq -e .ok >/dev/null ||
    die "Bot can't write to chat ${chat_id}"

  tmp="$(mktemp "${SECRET}.XXXX")"
  trap 'rm -f "$tmp"' EXIT
  printf '%s\n' \
    "# Telegram bot for prod alerts. Values ENCRYPTED. Change: mise run telegram" \
    "apiVersion: v1" "kind: Secret" "metadata:" "  name: alertmanager-telegram" "  namespace: ${NS}" \
    "type: Opaque" "stringData:" "  bot-token: ${token}" "  chat-id: \"${chat_id}\"" |
    sops encrypt --filename-override "$SECRET" --input-type yaml --output-type yaml /dev/stdin >"$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$SECRET"
  log "Saved ${SECRET} (encrypted). Commit it with .sops.yaml"

  if kubectl -n argocd get application prod >/dev/null 2>&1; then
    apply
  else
    log "Prod not running - mise run prod turns alerts on"
  fi
}

# --- cluster ---

value() { sops decrypt --extract "[\"stringData\"][\"$1\"]" "$SECRET"; }

apply() {
  local chat_id
  [ -f "$SECRET" ] || { log "Telegram: OFF - mise run telegram"; return; }
  chat_id="$(value chat-id 2>/dev/null)" || { log "Telegram: OFF - no key for ${SECRET}"; return; }
  [[ "$chat_id" =~ ^-?[0-9]+$ ]] || { log "Telegram: OFF - bad chat id, mise run telegram"; return; }
  kubectl get namespace "$NS" >/dev/null 2>&1 || kubectl create namespace "$NS" >/dev/null
  # Decrypted straight into cluster, never on disk
  sops decrypt --output-type json "$SECRET" | jq '.stringData |= map_values(tostring)' | kubectl apply -f - >/dev/null
  sed "s/__CHAT_ID__/${chat_id}/" "$CONFIG" | kubectl apply -f - >/dev/null
  log "Telegram: ON (mise run telegram:test)"
}

remove() {
  kubectl -n "$NS" delete alertmanagerconfig.monitoring.coreos.com/telegram secret/alertmanager-telegram \
    --ignore-not-found >/dev/null
}

test_alert() {
  kubectl -n "$NS" get alertmanagerconfig.monitoring.coreos.com/telegram >/dev/null 2>&1 ||
    die "Telegram OFF - mise run prod"
  jq -n '[{
    labels: {alertname: "TelegramTest", namespace: "prod", severity: "critical"},
    annotations: {summary: "Test alert - Telegram works", description: "Not real. Resolves in 2 min"},
    endsAt: (now + 120 | todate)
  }]' | curl -sf --max-time 10 --resolve "${ALERTMANAGER}:127.0.0.1" -H 'Content-Type: application/json' \
    --data @- "http://${ALERTMANAGER}/api/v2/alerts" >/dev/null || die "Alertmanager rejected alert"
  log "Sent. Message in ~30 s, \"resolved\" in few min"
}

check() {
  local file failed=0
  while IFS= read -r -d '' file; do
    if [ "$(sops filestatus "$file" | jq -r .encrypted)" != true ]; then
      printf 'NOT ENCRYPTED: %s\n' "$file" >&2
      failed=1
    fi
  done < <(git ls-files -z --cached --others --exclude-standard -- '*.enc.yaml')
  [ "$failed" = 0 ] || die "Plain text secrets: sops encrypt --in-place FILE"
}

case "${1:-}" in
  setup) setup ;;
  apply) apply ;;
  remove) remove ;;
  test) test_alert ;;
  check) check ;;
  *) die "usage: $0 setup|apply|remove|test|check" ;;
esac
