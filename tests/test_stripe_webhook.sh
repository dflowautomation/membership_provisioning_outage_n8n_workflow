#!/usr/bin/env bash
set -euo pipefail

# --- Configuration ---
WEBHOOK_URL="${WEBHOOK_URL:-https://your-n8n-domain.com/webhook/payment-succeeded}"
STRIPE_SECRET="${STRIPE_WEBHOOK_SECRET:-whsec_test_secret_123}"

TXN_ID="pi_test_$(date +%s)"
TEST_EMAIL="member.test@example.com"
FAILED=0

PAYLOAD=$(cat <<EOF
{"id":"evt_test_123","type":"checkout.session.completed","data":{"object":{"id":"cs_test_123","payment_intent":"${TXN_ID}","customer_details":{"email":"${TEST_EMAIL}"}}}}
EOF
)

sign_payload() {
  local timestamp="$1"
  local body="$2"
  local secret="$3"
  printf '%s.%s' "$timestamp" "$body" \
    | openssl dgst -sha256 -hmac "$secret" \
    | sed 's/^.* //'
}

send_request() {
  local label="$1"
  local sig_header="$2"
  local expected_status="$3"

  echo "=== $label ==="
  local response http_code body
  response=$(curl -sS -w "\n%{http_code}" \
    -X POST "$WEBHOOK_URL" \
    -H "Content-Type: application/json" \
    -H "Stripe-Signature: ${sig_header}" \
    --data-raw "$PAYLOAD")

  http_code="${response##*$'\n'}"
  body="${response%$'\n'*}"

  echo "$body"
  if [[ "$http_code" -eq "$expected_status" ]]; then
    echo "PASS: HTTP ${http_code} (expected ${expected_status})"
  else
    echo "FAIL: HTTP ${http_code} (expected ${expected_status})" >&2
    FAILED=$((FAILED + 1))
  fi
  echo ""
}

NOW=$(date +%s)
VALID_SIG=$(sign_payload "$NOW" "$PAYLOAD" "$STRIPE_SECRET")

# 1. New Signup (Expect: 200)
send_request "1. New Signup (Valid Signature)" "t=${NOW},v1=${VALID_SIG}" 200

# 2. Duplicate Retry (Expect: 200)
send_request "2. Duplicate Retry (Same txn_id: ${TXN_ID})" "t=${NOW},v1=${VALID_SIG}" 200

# 3. Invalid Signature (Expect: 401)
BAD_SIG=$(sign_payload "$NOW" "$PAYLOAD" "whsec_wrong_secret")
send_request "3. Invalid Signature (Wrong Secret)" "t=${NOW},v1=${BAD_SIG}" 401

# 4. Expired Timestamp / Replay Attack (Expect: 401)
OLD_TS=$((NOW - 600))
OLD_SIG=$(sign_payload "$OLD_TS" "$PAYLOAD" "$STRIPE_SECRET")
send_request "4. Replay Attack (Expired Timestamp)" "t=${OLD_TS},v1=${OLD_SIG}" 401

if [[ "$FAILED" -gt 0 ]]; then
  echo "Stripe webhook tests failed: ${FAILED} assertion(s) failed." >&2
  exit 1
fi

echo "All Stripe webhook assertions passed."
