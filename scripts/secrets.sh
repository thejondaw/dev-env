#!/usr/bin/env bash
# Secrets in Git, encrypted with SOPS + age (https://getsops.io). Files *.enc.yaml hold encrypted values;
# .sops.yaml - the public keys they are encrypted for. The private key never leaves your machine:
# SOPS_AGE_KEY_FILE (.mise.toml), ~/.config/sops/age/keys.txt.
#
#   edit [FILE]   open an encrypted file in $EDITOR, decrypted; sops encrypts it again on save
#                 (default: cluster/telegram/secret.enc.yaml). The first run creates your age key, .sops.yaml
#                 and the file - from a template with placeholders
#   check         every *.enc.yaml in the repository is encrypted - no secret in plain text (lint, git hook)
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

TELEGRAM="cluster/telegram/secret.enc.yaml"

ensure_key() {
  local key="${SOPS_AGE_KEY_FILE:?not set - run through mise: mise run secrets:edit}" dir
  [ -f "$key" ] && return
  dir="$(dirname "$key")"
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir"
    chmod 700 "$dir"
  fi
  # Classic X25519: a 62-character public key. The post-quantum default of age 1.4 has ~2000 characters -
  # not worth it for a token that can be revoked any time. File mode 600
  age-keygen -pq=false -o "$key" 2>/dev/null
  log "Created your age key: ${key}"
  log "  private - never commit or share it; back it up: without it the encrypted files can't be read"
}

# .sops.yaml: encrypt for your public key. Created once; afterwards your key must be one of its recipients
ensure_config() {
  local public
  public="$(age-keygen -y "$SOPS_AGE_KEY_FILE")"
  if [ -f .sops.yaml ]; then
    grep -q "$public" .sops.yaml || die ".sops.yaml encrypts for other keys, not yours (${public}).
  Copy the maintainer's key to ${SOPS_AGE_KEY_FILE}, or ask them to add yours (README: Secrets)"
    return
  fi
  cat >.sops.yaml <<EOF
# SOPS (https://getsops.io): who can decrypt the files *.enc.yaml. Created by "mise run secrets:edit".
# Public keys only - the private keys stay on the maintainers' machines (SOPS_AGE_KEY_FILE, .mise.toml).
# Another maintainer: add their public key (comma-separated), then re-encrypt each file: sops updatekeys FILE
creation_rules:
  - path_regex: \.enc\.yaml$
    # Kubernetes Secrets: only the values are encrypted - kind, name & namespace stay readable
    encrypted_regex: ^(data|stringData)$
    age: ${public}
# Same indentation as the rest of the repository (sops writes 4 spaces by default)
stores:
  yaml:
    indent: 2
EOF
  log "Created .sops.yaml: *.enc.yaml are encrypted for your public key ${public}"
}

telegram_template() {
  cat <<'EOF'
# Telegram alerts for prod: the bot & the chat Alertmanager writes to (scripts/telegram.sh).
# Encrypted with SOPS + age - the values only (.sops.yaml). Change: mise run secrets:edit
#   bot-token  from @BotFather (/newbot), like 123456789:AAE...
#   chat-id    your chat with the bot: send it a message, then open
#              https://api.telegram.org/bot<token>/getUpdates -> "chat":{"id":...}
# (comments under stringData would be encrypted too)
apiVersion: v1
kind: Secret
metadata:
  name: alertmanager-telegram
  namespace: prod
type: Opaque
stringData:
  bot-token: REPLACE-ME
  chat-id: "REPLACE-ME"
EOF
}

edit() {
  local file="${1:-$TELEGRAM}" status=0
  if ! command -v sops >/dev/null || ! command -v age-keygen >/dev/null; then
    die "sops & age are required - run through mise"
  fi
  # Files exist already: a new key couldn't read them - this machine needs the maintainer's key
  [ -f "$SOPS_AGE_KEY_FILE" ] || [ ! -f .sops.yaml ] ||
    die "no age key at ${SOPS_AGE_KEY_FILE} - copy it from the machine it was created on (README: Secrets)"
  ensure_key
  ensure_config
  if [ ! -f "$file" ]; then
    [ "$file" = "$TELEGRAM" ] || die "${file} doesn't exist (a template exists for ${TELEGRAM} only)"
    mkdir -p "$(dirname "$file")"
    # Placeholders only - encrypted before any real value is typed in
    telegram_template >"$file"
    sops encrypt --in-place "$file"
    log "Created ${file}: replace both REPLACE-ME in the editor, save & close"
  fi
  sops edit "$file" || status=$?
  case "$status" in
    0) log "Saved, encrypted: ${file}. Commit it together with .sops.yaml" ;;
    200) log "No changes" ;; # sops: the file was not modified
    *) exit "$status" ;;
  esac
}

check() {
  local file failed=0
  while IFS= read -r -d '' file; do
    if [ "$(sops filestatus "$file" | jq -r .encrypted)" != true ]; then
      printf 'NOT ENCRYPTED: %s\n' "$file" >&2
      failed=1
    fi
  done < <(git ls-files -z --cached --others --exclude-standard -- '*.enc.yaml')
  [ "$failed" = 0 ] || die "secrets in plain text - encrypt: sops encrypt --in-place FILE (or use mise run secrets:edit)"
}

case "${1:-}" in
  edit) shift; edit "$@" ;;
  check) check ;;
  *) die "usage: $0 edit [FILE] | check" ;;
esac
