#!/usr/bin/env bash
set -euo pipefail

# --- Configuration ---
WEBHOOK_URL="${WEBHOOK_URL:-https://your-n8n-domain.com/webhook/dlq-command}"
SLACK_SECRET="${SLACK_SIGNING_SECRET:-your_slack_signing_secret}"
TEST_TXN_ID="${TEST_TXN_ID:-pi_test_123456}"

ADMIN_USER_ID="${ADMIN_USER_ID:-U0123ABCD}"
OPS_CHANNEL_ID="${OPS_CHANNEL_ID:-C0123OPS}"
UNAUTH_USER_ID="U9999UNAUTH"
OTHER_CHANNEL_ID="C9999GENERAL"

FAILED=0

sign_slack() {
  local timestamp="$1"
  local body="$2"
  local secret="$3"
  local hex
  hex=$(printf 'v0:%s:%s' "$timestamp" "$body" \
    | openssl dgst -sha256 -hmac "$secret" \
    | sed 's/^.* //')
  printf 'v0=%s' "$hex"
}

send_slack_command() {
  local label="$1"
  local text_arg="$2"
  local timestamp="$3"
  local secret="$4"
  local user_id="$5"
  local channel_id="$6"
  local expected_status="$7"

  local encoded_text body sig response http_code resp_body
  encoded_text=$(printf '%s' "$text_arg" | sed 's/ /%20/g')
  body="command=%2Fdlq&text=${encoded_text}&user_id=${user_id}&channel_id=${channel_id}"
  sig=$(sign_slack "$timestamp" "$body" "$secret")

  echo "=== $label ==="
  response=$(curl -sS -w "\n%{http_code}" \
    -X POST "$WEBHOOK_URL" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    -H "X-Slack-Request-Timestamp: ${timestamp}" \
    -H "X-Slack-Signature: ${sig}" \
    --data-raw "$body")

  http_code="${response##*$'\n'}"
  resp_body="${response%$'\n'*}"

  echo "$resp_body"
  if [[ "$http_code" -eq "$expected_status" ]]; then
    echo "PASS: HTTP ${http_code} (expected ${expected_status})"
  else
    echo "FAIL: HTTP ${http_code} (expected ${expected_status})" >&2
    FAILED=$((FAILED + 1))
  fi
  echo ""
}

NOW=$(date +%s)

# 1. /dlq list by non-admin outside ops channel (Expect: 200)
send_slack_command "1. /dlq list (Read-Only, Any User)" "list" "$NOW" "$SLACK_SECRET" "$UNAUTH_USER_ID" "$OTHER_CHANNEL_ID" 200

# 2. /dlq replay <txn_id> by authorized admin (Expect: 200)
send_slack_command "2. /dlq replay ${TEST_TXN_ID} (Authorized Admin)" "replay ${TEST_TXN_ID}" "$NOW" "$SLACK_SECRET" "$ADMIN_USER_ID" "$OPS_CHANNEL_ID" 200

# 3. /dlq replay all by authorized admin (Expect: 200)
send_slack_command "3. /dlq replay all (Authorized Admin)" "replay all" "$NOW" "$SLACK_SECRET" "$ADMIN_USER_ID" "$OPS_CHANNEL_ID" 200

# 4. RBAC Denial: /dlq replay all by unauthorized user outside ops channel (Expect: 200 + ephemeral body)
send_slack_command "4. RBAC Denial: /dlq replay all (Unauthorized User & Channel)" "replay all" "$NOW" "$SLACK_SECRET" "$UNAUTH_USER_ID" "$OTHER_CHANNEL_ID" 200

# 5. Invalid Signature (Expect: 401)
send_slack_command "5. Invalid Signature (Wrong Secret)" "list" "$NOW" "wrong_signing_secret" "$ADMIN_USER_ID" "$OPS_CHANNEL_ID" 401

# 6. Replay Attack (Expect: 401)
OLD_TS=$((NOW - 600))
send_slack_command "6. Replay Attack (Expired Timestamp)" "list" "$OLD_TS" "$SLACK_SECRET" "$ADMIN_USER_ID" "$OPS_CHANNEL_ID" 401

if [[ "$FAILED" -gt 0 ]]; then
  echo "Slack /dlq tests failed: ${FAILED} assertion(s) failed." >&2
  exit 1
fi

echo "All Slack /dlq assertions passed."
